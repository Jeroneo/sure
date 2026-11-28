import json
import tempfile
from pathlib import Path
from unittest import mock
import unittest
from datetime import datetime, timezone
from gold_tracker import prepare_quote as original_prepare_quote

def prepare_quote(raw, now):
    return original_prepare_quote(raw, now, 'sure-gold:synthetic:v1')

NOW = datetime(2026, 11, 18, 12, tzinfo=timezone.utc)


def raw(**changes):
    q = {'symbol': 'XAU', 'currency': 'EUR', 'price': 3500.02,
         'updatedAt': '2026-11-18T11:59:00Z', 'exchangeRate': 0.91}
    q.update(changes)
    return json.dumps(q).encode()


class QuoteTests(unittest.TestCase):
    def test_exact_quarter_ounce_round_half_up(self):
        q = prepare_quote(raw(), NOW)
        self.assertEqual(q['amount'], '875.01')
        self.assertEqual(q['fine_troy_ounces'], '0.25')
        self.assertEqual(q['currency'], 'EUR')
        self.assertEqual(q['date'], '2026-11-18')

    def test_wrong_symbol_rejected(self):
        with self.assertRaises(ValueError): prepare_quote(raw(symbol='XAG'), NOW)

    def test_wrong_currency_rejected(self):
        with self.assertRaises(ValueError): prepare_quote(raw(currency='USD'), NOW)

    def test_old_quote_rejected(self):
        with self.assertRaises(ValueError): prepare_quote(raw(updatedAt='2026-11-13T11:00:00Z'), NOW)

    def test_future_quote_rejected(self):
        with self.assertRaises(ValueError): prepare_quote(raw(updatedAt='2026-11-18T12:10:00Z'), NOW)

    def test_timestamp_requires_utc_zone(self):
        with self.assertRaises(ValueError): prepare_quote(raw(updatedAt='2026-11-18T11:59:00'), NOW)

    def test_weekend_age_is_supported(self):
        self.assertEqual(prepare_quote(raw(updatedAt='2026-11-15T12:00:00Z'), NOW)['date'], '2026-11-15')

    def test_nonpositive_and_out_of_policy_quotes_rejected(self):
        for price in [0, -1, 1, 100001, True, None]:
            with self.subTest(price=price), self.assertRaises(ValueError):
                prepare_quote(raw(price=price), NOW)

    def test_nonfinite_and_overflow_literals_rejected(self):
        for value in ['NaN', 'Infinity', '-Infinity', '1e9999']:
            data = raw().replace(b'3500.02', value.encode())
            with self.subTest(value=value), self.assertRaises(ValueError): prepare_quote(data, NOW)

    def test_duplicate_fields_rejected(self):
        data = raw().replace(b'"symbol": "XAU"', b'"symbol":"XAG","symbol":"XAU"')
        with self.assertRaises(ValueError): prepare_quote(data, NOW)

    def test_oversized_body_rejected(self):
        with self.assertRaises(ValueError): prepare_quote(raw(extra='x'*17000), NOW)

    def test_invalid_utf8_rejected(self):
        with self.assertRaises(ValueError): prepare_quote(b'\xff', NOW)

    def test_missing_price_rejected(self):
        data = json.loads(raw()); del data['price']
        with self.assertRaises(ValueError): prepare_quote(json.dumps(data).encode(), NOW)


    def test_invalid_quote_does_not_reach_docker_or_replace_last_success(self):
        import gold_tracker
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            config = root / 'config.json'
            config.write_text(json.dumps({k: 'a'*8+'-'+ 'b'*4+'-'+ 'c'*4+'-'+ 'd'*4+'-'+ 'e'*12 for k in ['family_id', 'owner_id', 'account_id']} | {'marker': 'sure-gold:synthetic:v1', 'lock_name': 'sure-gold:synthetic:lock', 'name': 'Synthetic gold', 'purchase_date': '2000-01-01', 'cost': '100.00'}))
            success = root / 'last-success.json'
            success.write_text('previous-good-result')
            with mock.patch('sys.argv', ['gold', '--config', str(config), '--state-dir', str(root), '--container', 'synthetic']), mock.patch.object(gold_tracker, 'fetch_quote', return_value=raw(currency='USD')), mock.patch.object(gold_tracker.subprocess, 'run') as run:
                with self.assertRaises(ValueError): gold_tracker.main()
                run.assert_not_called()
            self.assertEqual(success.read_text(), 'previous-good-result')

    def test_synthetic_success_builds_configured_bridge_and_receipt(self):
        import gold_tracker
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            identity = 'a'*8+'-'+ 'b'*4+'-'+ 'c'*4+'-'+ 'd'*4+'-'+ 'e'*12
            config = root / 'config.json'
            config.write_text(json.dumps({k: identity for k in ['family_id', 'owner_id', 'account_id']} | {
                'marker': 'sure-gold:synthetic:v1', 'name': 'Synthetic gold',
                'lock_name': 'sure-gold:synthetic:lock',
                'purchase_date': '2000-01-01', 'cost': '100.00'}))
            args = ['gold', '--config', str(config), '--state-dir', str(root), '--container', 'synthetic', '--docker', '/fake/docker']
            response = SimpleNamespace(returncode=0, stdout=b'GOLD_RESULT={"status":"updated"}\n', stderr=b'')
            with mock.patch('sys.argv', args), mock.patch.object(gold_tracker, 'fetch_quote', return_value=raw()), mock.patch.object(gold_tracker, 'datetime') as clock, mock.patch.object(gold_tracker.subprocess, 'run', return_value=response) as run, mock.patch('builtins.print'):
                clock.now.return_value = NOW
                clock.strptime = datetime.strptime
                clock.fromisoformat = datetime.fromisoformat
                gold_tracker.main()
            self.assertEqual(run.call_args.args[0][:4], ['/fake/docker', 'exec', '-i', 'synthetic'])
            bridge = run.call_args.kwargs['input'].decode()
            self.assertIn('ENV["SURE_GOLD_" + k.upcase] = v', bridge)
            self.assertIn('Account.uncached', bridge)
            import base64
            settings = json.loads(base64.b64decode(bridge.split('Base64.strict_decode64("', 1)[1].split('"', 1)[0]))
            self.assertEqual('sure-gold:synthetic:lock', settings['lock_name'])
            self.assertEqual(json.loads((root / 'last-success.json').read_text())['quote']['marker'], 'sure-gold:synthetic:v1')

    def test_fetch_failure_leaves_last_good_quote_untouched(self):
        import gold_tracker
        from urllib.error import URLError
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with mock.patch.object(gold_tracker.urllib.request, 'urlopen', side_effect=URLError('offline')):
                with self.assertRaises(URLError): gold_tracker.fetch_quote(root, NOW, 'sure-gold:synthetic:v1')
            self.assertFalse((root / 'last-quote.json').exists())


if __name__ == '__main__': unittest.main()
