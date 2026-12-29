"""Regression checks for the shipped SQL migration/upsert and mock deletion semantics."""
import copy
import json
import re
import sqlite3
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'MockServer'))
from mock_jmap_server import methods


def swift_function(source, signature):
    """The text of a Swift function, up to the brace closing it at the same indentation."""
    body = source.split(signature, 1)[1]
    return body.split('\n    }\n', 1)[0]


def current_schema(source):
    db = sqlite3.connect(':memory:')
    for version in (1, 2, 5):
        db.executescript(re.search(r'executeScript\("""(.*?)"""\)',
                                   swift_function(source, f'private func migrateToV{version}('), re.S).group(1))
    for sql in re.findall(r'database.execute\("([^"\n]+)"\)', swift_function(source, 'private func migrateToV4(')):
        db.execute(sql)
    return db


class MailboxStorageTests(unittest.TestCase):
    def test_v3_upgrade_and_account_scoped_round_trip(self):
        source = (ROOT / 'Barker/Store/MailStore.swift').read_text()
        db = sqlite3.connect(':memory:')
        db.executescript('''
            CREATE TABLE mailbox(account TEXT, id TEXT, name TEXT, parentId TEXT,
                role TEXT, sortOrder INTEGER, totalEmails INTEGER, unreadEmails INTEGER,
                PRIMARY KEY(account,id));
            CREATE TABLE sync_state(account TEXT, key TEXT, value TEXT);
            INSERT INTO mailbox VALUES('a','same','Existing',NULL,NULL,0,5,2);
            INSERT INTO sync_state VALUES('a','Mailbox','old');
            INSERT INTO sync_state VALUES('a','Email','keep');
            PRAGMA user_version=3;
        ''')
        migration = source.split('private func migrateToV4', 1)[1].split('private func backfillRecipients', 1)[0]
        with db:
            for sql in re.findall(r'database.execute\("([^"\n]+)"\)', migration):
                db.execute(sql)
        self.assertEqual(db.execute('PRAGMA user_version').fetchone()[0], 4)
        self.assertEqual(db.execute('SELECT name,totalEmails,unreadEmails,isSubscribed,myRights FROM mailbox').fetchone(),
                         ('Existing',5,2,None,None))
        self.assertEqual(db.execute('SELECT key,value FROM sync_state').fetchall(), [('Email','keep')])
        upsert = re.search(r'INSERT INTO mailbox \(account, id, name,.*?;', source, re.S).group(0)
        rights = json.dumps({'mayRename':False,'mayDelete':True})
        db.execute(upsert, ('a','same','Renamed',None,None,0,5,2,0,rights))
        db.execute(upsert, ('b','same','Other account',None,None,0,0,0,1,None))
        self.assertEqual(db.execute('SELECT name,isSubscribed,myRights FROM mailbox WHERE account="a"').fetchone(),
                         ('Renamed',0,rights))
        self.assertEqual(db.execute('SELECT name FROM mailbox WHERE account="b"').fetchone()[0], 'Other account')
        db.close()

    def test_account_removal_covers_every_table_and_only_that_account(self):
        source = (ROOT / 'Barker/Store/MailStore.swift').read_text()
        removal = swift_function(source, 'private func deleteData(account: String)')
        deleted_tables = re.findall(r'"(\w+)"', re.search(r'for table in \[(.*?)\]', removal, re.S).group(1))
        blob_delete = re.search(r'"(DELETE FROM blob [^"]+)"', removal).group(1)
        fts_delete = re.search(r'"(DELETE FROM envelope_fts [^"]+)"', removal).group(1)

        db = current_schema(source)
        tables = [name for name, in db.execute("SELECT name FROM sqlite_master WHERE type='table'")
                  if 'account' in [column[1] for column in db.execute(f'PRAGMA table_info({name})')]]
        # A table added by a later migration has to be added to the removal as well.
        self.assertEqual(sorted(deleted_tables + ['blob']), sorted(tables))
        # These are only ever written along with `envelope`, `recipient` and `compose_draft`.
        cached_accounts = re.search(r'cachedAccountsQuery = """(.*?)"""', source, re.S).group(1)
        self.assertEqual(sorted(re.findall(r'FROM (\w+)', cached_accounts) + ['mailbox_email', 'recipient_source', 'compose_attachment']),
                         sorted(tables))

        for account in ('gone', 'kept'):
            for table in tables:
                # Every NOT NULL column without a default, so the row can be inserted.
                columns = [column[1] for column in db.execute(f'PRAGMA table_info({table})')
                           if column[3] and column[4] is None]
                db.execute(f"INSERT INTO {table} ({','.join(columns)}) VALUES ({','.join('?' * len(columns))})",
                           [account if column == 'account' else 'x' for column in columns])
            rowid = db.execute('SELECT rowid FROM envelope WHERE account = ?', (account,)).fetchone()[0]
            db.execute("INSERT INTO envelope_fts (rowid, subject, sender, preview) VALUES (?, ?, '', '')",
                       (rowid, account))

        self.assertEqual(db.execute(cached_accounts).fetchall(), [('gone',), ('kept',)])

        db.execute(blob_delete, ('gone', 'x'))
        # The search index is found through `envelope`, so it has to be cleared before it.
        self.assertLess(removal.index('envelope_fts'), removal.index('for table in'))
        db.execute(fts_delete, ('gone',))
        for table in deleted_tables:
            db.execute(f'DELETE FROM {table} WHERE account = ?', ('gone',))

        for table in tables:
            self.assertEqual(db.execute(f'SELECT account FROM {table}').fetchall(), [('kept',)], table)
        self.assertEqual(db.execute('SELECT subject FROM envelope_fts').fetchall(), [('kept',)])
        db.close()

    def test_mock_delete_preserves_messages_with_other_mailboxes(self):
        boxes, emails = copy.deepcopy(methods.MAILBOXES), copy.deepcopy(methods.EMAILS)
        try:
            methods.MAILBOXES[:] = [dict(id='custom',name='Custom',role=None), dict(id='other',name='Other',role=None)]
            methods.EMAILS.clear()
            methods.EMAILS.update({
                'only':dict(id='only', mailboxIds={'custom':True}),
                'shared':dict(id='shared',mailboxIds={'custom':True,'other':True}),
            })
            denied = methods.handle_mailbox_set({'destroy':['custom']}, {})
            self.assertEqual(denied['notDestroyed']['custom']['type'], 'mailboxHasEmail')
            self.assertIn('only', methods.EMAILS)
            result = methods.handle_mailbox_set({'destroy':['custom'],'onDestroyRemoveEmails':True}, {})
            self.assertEqual(result['destroyed'], ['custom'])
            self.assertNotIn('only',methods.EMAILS)
            self.assertEqual(methods.EMAILS['shared']['mailboxIds'], {'other':True})
        finally:
            methods.MAILBOXES[:] = boxes
            methods.EMAILS.clear()
            methods.EMAILS.update(emails)

    def test_mock_rejects_cycles_and_preserves_subscription(self):
        boxes = copy.deepcopy(methods.MAILBOXES)
        try:
            methods.MAILBOXES[:] = [dict(id='parent',name='Parent',role=None),
                                   dict(id='child',name='Child',role=None,parentId='parent')]
            result = methods.handle_mailbox_set({'update':{'parent':{'parentId':'child'}}}, {})
            self.assertEqual(result['notUpdated']['parent']['type'], 'invalidProperties')
            result = methods.handle_mailbox_set({'update':{'child':{'isSubscribed':False,'name':'Hidden'}}}, {})
            self.assertIn('child',result['updated'])
            self.assertFalse(methods.MAILBOXES[1]['isSubscribed'])
            result = methods.handle_mailbox_set({'destroy':['parent'],'onDestroyRemoveEmails':True}, {})
            self.assertEqual(result['notDestroyed']['parent']['type'], 'mailboxHasChild')
        finally:
            methods.MAILBOXES[:] = boxes


if __name__ == '__main__':
    unittest.main()
