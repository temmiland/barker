import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FORMAT = re.compile(r'%(?:(\d+)\$)?(ll[du]|[du@f])')


def units(node):
    if 'stringUnit' in node:
        yield node['stringUnit']['value']
    for child in node.get('variations', {}).values():
        for variant in child.values():
            yield from units(variant)


def arguments(value):
    return sorted((int(position) if position else i + 1, kind)
                  for i, (position, kind) in enumerate(FORMAT.findall(value)))


LITERAL = re.compile(
    r'(?:String\(localized:|\bText\(|\bButton\(|\bLabel\(|\bSection\(|\bToggle\(|\bPicker\('
    r'|\bTextField\(|\bSecureField\(|\bNavigationLink\(|\bLabeledContent\(|\bContentUnavailableView\('
    r'|\.accessibility(?:Label|Hint|Value)\(|\.navigationTitle\(|\.help\(|\.alert\(|\.confirmationDialog\()\s*"')
PLACEHOLDER = '\0'
ESCAPES = {'n': '\n', 't': '\t'}


def localized_literals(source):
    """The keys Swift looks up, with a placeholder for every interpolated value."""
    for match in LITERAL.finditer(source):
        key, i = '', match.end()
        while source[i] != '"':
            if source.startswith('\\(', i):
                depth, i = 1, i + 2
                while depth:
                    depth += {'(': 1, ')': -1}.get(source[i], 0)
                    i += 1
                key += PLACEHOLDER
            elif source[i] == '\\':
                key += ESCAPES.get(source[i + 1], source[i + 1])
                i += 2
            else:
                key += source[i]
                i += 1
        yield key


class LocalizationTests(unittest.TestCase):
    def test_translations_preserve_format_arguments(self):
        for target in ['Barker', 'NotificationServiceExtension', 'NotificationContentExtension']:
            catalog = json.loads((ROOT / target / 'Localizable.xcstrings').read_text())
            self.assertEqual(catalog['sourceLanguage'], 'de')
            self.assertTrue(catalog['strings'])
            for key, entry in catalog['strings'].items():
                for language in ['de', 'en']:
                    with self.subTest(target=target, key=key, language=language):
                        values = list(units(entry['localizations'][language]))
                        self.assertTrue(values)
                        for value in values:
                            self.assertEqual(arguments(key), arguments(value))
                            self.assertNotRegex(value, r'\{\d+\}')

    def test_every_text_in_the_code_is_translated(self):
        # A missing key is no build error: the app then shows German in every language.
        for target in ['Barker', 'NotificationServiceExtension', 'NotificationContentExtension']:
            catalog = json.loads((ROOT / target / 'Localizable.xcstrings').read_text())
            keys = {FORMAT.sub(PLACEHOLDER, key) for key in catalog['strings']}
            for folder in [target, 'Shared']:
                for path in sorted((ROOT / folder).rglob('*.swift')):
                    for literal in localized_literals(path.read_text()):
                        # Only an interpolated value: nothing to translate.
                        if not literal.replace(PLACEHOLDER, '').strip():
                            continue
                        with self.subTest(target=target, file=path.name, key=literal):
                            self.assertIn(literal, keys)

    def test_counted_status_uses_singular_and_plural(self):
        catalog = json.loads((ROOT / 'Barker/Localizable.xcstrings').read_text())
        for key in [
            'Offline – %lld Änderungen warten', '%lld Änderungen werden gesendet',
            'Geteilt wurden %lld Anhänge.', 'Geteilt wurden %lld PDFs.',
            '%lld E-Mails liegen vorübergehend doppelt vor',
        ]:
            for language in ['de', 'en']:
                forms = catalog['strings'][key]['localizations'][language]['variations']['plural']
                self.assertEqual(set(forms), {'one', 'other'})
                self.assertNotEqual(forms['one'], forms['other'])

    def test_extension_shared_messages_match_app(self):
        app = json.loads((ROOT / 'Barker/Localizable.xcstrings').read_text())['strings']
        for target in ['NotificationServiceExtension', 'NotificationContentExtension']:
            strings = json.loads((ROOT / target / 'Localizable.xcstrings').read_text())['strings']
            for key in strings.keys() & app.keys():
                self.assertEqual(strings[key], app[key], (target, key))

if __name__ == '__main__':
    unittest.main()
