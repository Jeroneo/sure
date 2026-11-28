"""Daily, single-asset EUR gold valuation. No trades or cash movements."""
import argparse
import base64
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import urllib.request
from datetime import datetime, timezone
from decimal import Decimal, InvalidOperation, ROUND_HALF_UP
from pathlib import Path

SOURCE = 'https://api.gold-api.com/price/XAU/EUR'
MAX_BODY = 16384


def reject_constant(value):
    raise ValueError('Nonfinite JSON number')


def unique_object(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise ValueError('Duplicate JSON field')
        obj[key] = value
    return obj


def prepare_quote(raw, now, marker):
    if not isinstance(raw, bytes) or len(raw) > MAX_BODY:
        raise ValueError('Invalid quote body size/type')
    try:
        quote = json.loads(raw.decode('utf-8'), parse_float=Decimal,
                           parse_constant=reject_constant, object_pairs_hook=unique_object)
        if not isinstance(quote, dict) or quote.get('symbol') != 'XAU' or quote.get('currency') != 'EUR':
            raise ValueError('Wrong metal or quote currency')
        price = quote.get('price')
        if isinstance(price, bool) or not isinstance(price, (int, Decimal)):
            raise ValueError('Quote price must be numeric')
        rate = Decimal(price)
        if not rate.is_finite() or not Decimal('100') <= rate <= Decimal('100000'):
            raise ValueError('Price outside permitted EUR/troy-ounce range')
        stamp = quote.get('updatedAt')
        if not isinstance(stamp, str) or not re.fullmatch(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z', stamp):
            raise ValueError('Quote timestamp must be explicit UTC')
        observed = datetime.fromisoformat(stamp.replace('Z', '+00:00'))
        age = (now - observed).total_seconds()
        if age < -300 or age > 96 * 3600:
            raise ValueError('Future or stale quote')
        amount = (rate * Decimal('0.25')).quantize(Decimal('0.01'), rounding=ROUND_HALF_UP)
        return {'source': SOURCE, 'marker': marker, 'currency': 'EUR',
                'fine_troy_ounces': '0.25', 'quote_updated_at': stamp,
                'date': observed.date().isoformat(), 'price_eur_per_oz': str(rate),
                'amount': str(amount), 'source_sha256': hashlib.sha256(raw).hexdigest()}
    except (KeyError, TypeError, InvalidOperation, UnicodeError) as exc:
        raise ValueError('Malformed quote') from exc


def atomic_write(path, data):
    temp = path.with_name(path.name + '.next')
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'wb') as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temp, path)
    fd = os.open(path.parent, os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def fetch_quote(state, now, marker):
    cache = state / 'last-quote.json'
    if cache.exists() and 0 <= now.timestamp() - cache.stat().st_mtime < 30:
        return cache.read_bytes()
    request = urllib.request.Request(SOURCE, headers={'Accept': 'application/json', 'User-Agent': 'SureGoldValuation/1.0'})
    with urllib.request.urlopen(request, timeout=20) as response:
        if response.status != 200 or response.geturl() != SOURCE or response.headers.get_content_type() != 'application/json':
            raise ValueError('Unexpected price response')
        raw = response.read(MAX_BODY + 1)
    prepare_quote(raw, now, marker)
    atomic_write(cache, raw)
    return raw


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--config', type=Path, required=True)
    parser.add_argument('--state-dir', type=Path, required=True)
    parser.add_argument('--container', required=True)
    parser.add_argument('--docker', default='/usr/bin/docker')
    args = parser.parse_args()
    state = args.state_dir
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (state / 'run.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        config = json.loads(args.config.read_text())
        if set(config) != {'family_id', 'owner_id', 'account_id', 'marker', 'lock_name', 'name', 'purchase_date', 'cost'}:
            raise ValueError('Invalid configuration fields')
        if not all(isinstance(config[k], str) and re.fullmatch(r'[0-9a-f-]{36}', config[k]) for k in ('family_id', 'owner_id', 'account_id')):
            raise ValueError('Invalid target identity configuration')
        if not isinstance(config['marker'], str) or not re.fullmatch(r'[A-Za-z0-9:.-]{1,100}', config['marker']):
            raise ValueError('Invalid integration marker')
        if not isinstance(config['lock_name'], str) or not re.fullmatch(r'[A-Za-z0-9:._-]{1,100}', config['lock_name']):
            raise ValueError('Invalid advisory lock identity')
        if not isinstance(config['name'], str) or not config['name'].strip():
            raise ValueError('Invalid account name')
        if not isinstance(config['cost'], str) or not re.fullmatch(r'(?:0|[1-9][0-9]*)\.[0-9]{2}', config['cost']) or Decimal(config['cost']) <= 0:
            raise ValueError('Invalid purchase cost')
        if not isinstance(config['purchase_date'], str) or not re.fullmatch(r'\d{4}-\d{2}-\d{2}', config['purchase_date']):
            raise ValueError('Invalid purchase date')
        datetime.strptime(config['purchase_date'], '%Y-%m-%d')
        now = datetime.now(timezone.utc)
        quote = prepare_quote(fetch_quote(state, now, config['marker']), now, config['marker'])
        payload = dict(quote, **{k: config[k] for k in ('family_id', 'owner_id', 'account_id')})
        encoded = base64.b64encode(json.dumps(payload).encode()).decode()
        writer = Path(__file__).with_name('writer.rb').read_text()
        settings = base64.b64encode(json.dumps({k: config[k] for k in ('marker', 'lock_name', 'name', 'purchase_date', 'cost')}).encode()).decode()
        prefix = 'require "json"; require "base64"; JSON.parse(Base64.strict_decode64("' + settings + '")).each { |k,v| ENV["SURE_GOLD_" + k.upcase] = v }\n'
        bridge = '\nrequire "base64"\npayload=JSON.parse(Base64.strict_decode64("' + encoded + '"))\nresult=SureGoldWriter.apply(payload)\n'
        bridge += '''SureGoldWriter.wait_for_sync!(result["sync_id"]) if result["sync_id"]
account=Account.uncached { Account.find(payload.fetch("account_id")) }
raise "Cached balance readback mismatch" unless account.balance==BigDecimal(payload.fetch("amount"))
raise "Purchase cost changed" unless account.opening_anchor_balance==BigDecimal(ENV.fetch("SURE_GOLD_COST"))
puts "GOLD_RESULT="+result.merge("balance_eur"=>account.balance.to_s("F"),"opening_cost_eur"=>account.opening_anchor_balance.to_s("F")).to_json
'''
        run = subprocess.run([args.docker, 'exec', '-i', args.container, './bin/rails', 'runner', '-'],
                             input=(prefix + writer + bridge).encode(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=150)
        atomic_write(state / 'last-run.stdout', run.stdout)
        atomic_write(state / 'last-run.stderr', run.stderr)
        if run.returncode:
            raise RuntimeError('Sure write/readback failed; see protected last-run logs')
        lines = [line[len('GOLD_RESULT='):] for line in run.stdout.decode().splitlines() if line.startswith('GOLD_RESULT=')]
        if len(lines) != 1:
            raise ValueError('Missing unique Sure acknowledgement')
        result = json.loads(lines[0])
        receipt = {'completed_at': datetime.now(timezone.utc).isoformat(), 'quote': quote, 'result': result}
        blob = json.dumps(receipt, sort_keys=True).encode() + b'\n'
        with (state / 'observations.jsonl').open('ab') as journal:
            journal.write(blob)
            journal.flush()
            os.fsync(journal.fileno())
        atomic_write(state / 'last-success.json', blob)
        print(json.dumps(receipt))


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print('sure-gold failed: ' + str(error), file=sys.stderr)
        sys.exit(1)
