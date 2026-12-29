"""Checks the mock's EmailSubmission semantics that the app's sending tests rely on."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'MockServer'))
from mock_jmap_server import methods
from mock_jmap_server.state import SimulatedNetworkFailure


class SubmissionTests(unittest.TestCase):
    def setUp(self):
        self.addCleanup(methods.handle_debug_faults, {}, {})
        created = methods.handle_email_set(
            {'create': {'d': {'mailboxIds': {'mb-drafts': True}, 'keywords': {'$draft': True}, 'subject': 's'}}},
            {'created': {}})
        self.email_id = created['created']['d']['id']

    def submit(self, state=None):
        return methods.handle_submission_set(
            {'ifInState': state, 'create': {'sub': {'emailId': self.email_id, 'identityId': 'i1'}},
             'onSuccessUpdateEmail': {'#sub': {'keywords/$draft': None}}},
            {'created': {}, 'submission_emails': {}})

    def submissions(self):
        ids = methods.handle_submission_query({'filter': {'emailIds': [self.email_id]}}, {})['ids']
        return methods.handle_submission_get({'ids': ids}, {})

    def test_outdated_state_is_refused(self):
        state = self.submissions()['state']
        self.assertIn('sub', self.submit(state)['created'])
        self.assertEqual(self.submit(state)['__error__']['type'], 'stateMismatch')
        self.assertEqual([s['emailId'] for s in self.submissions()['list']], [self.email_id])
        self.assertNotIn('$draft', methods.EMAILS[self.email_id]['keywords'])

    def test_faults_drop_the_request_or_only_its_answer(self):
        methods.handle_debug_faults({'submission': 'before'}, {})
        self.assertRaises(SimulatedNetworkFailure, self.submit)
        self.assertEqual(self.submissions()['list'], [])
        methods.handle_debug_faults({'submission': 'after', 'thenUnreachable': True}, {})
        self.assertRaises(SimulatedNetworkFailure, self.submit)
        self.assertRaises(SimulatedNetworkFailure, self.submissions)
        methods.handle_debug_faults({}, {})
        self.assertEqual(len(self.submissions()['list']), 1)


if __name__ == '__main__':
    unittest.main()
