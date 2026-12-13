#!/usr/bin/env python3
from pathlib import Path
import base64, os, secrets, re, sys
root = Path(__file__).resolve().parent.parent
template = root / '.env.example'
target = root / '.env'
if target.exists():
    print('[INFO] .env sudah ada; tidak diubah.')
    raise SystemExit(0)
if not template.is_file():
    print('[ERROR] .env.example tidak ditemukan.', file=sys.stderr)
    raise SystemExit(1)
text = template.read_text()
fernet = base64.urlsafe_b64encode(os.urandom(32)).decode()
text = text.replace('CHANGE_ME_GENERATE_32_BYTE_BASE64_FERNET_KEY', fernet)
# Use long URL-safe random values for all remaining placeholders.
text = re.sub(r'CHANGE_ME_[A-Z0-9_]+', lambda m: secrets.token_urlsafe(32), text)
target.write_text(text)
os.chmod(target, 0o600)
print('[OK] .env dibuat dengan secret acak lokal dan permission 600.')
print('[SECURITY] Jangan kirim atau commit .env.')
