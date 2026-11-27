import argparse
import hashlib
import json
import os
from pathlib import Path
import sys
import urllib.request
import zipfile

for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, 'reconfigure'):
        try:
            _stream.reconfigure(encoding='utf-8')
        except Exception:
            pass

MODEL_URL = 'https://argos-net.com/v1/translate-en_zh-1_9.argosmodel'
EXPECTED_SHA256 = '433e7c4f034d87fbe2353161e05f18646d7999452f801a4e1f0378522b9850ab'


def detect_proxy(explicit_proxy=''):
    if explicit_proxy:
        return explicit_proxy if '://' in explicit_proxy else f'http://{explicit_proxy}'
    for env_key in ('HTTPS_PROXY', 'HTTP_PROXY', 'https_proxy', 'http_proxy'):
        val = os.environ.get(env_key, '').strip()
        if val:
            return val if '://' in val else f'http://{val}'
    if os.name == 'nt':
        try:
            import winreg
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r'Software\Microsoft\Windows\CurrentVersion\Internet Settings') as key:
                enabled, _ = winreg.QueryValueEx(key, 'ProxyEnable')
                if int(enabled) == 1:
                    server, _ = winreg.QueryValueEx(key, 'ProxyServer')
                    raw = str(server).strip()
                    if '=' in raw:
                        parts = [p.strip() for p in raw.split(';') if p.strip()]
                        picked = next((p.split('=', 1)[1] for p in parts if p.lower().startswith(('https=', 'http='))), '')
                        raw = picked
                    elif raw.lower().startswith('socks'):
                        raw = ''
                    if raw:
                        return raw if '://' in raw else f'http://{raw}'
        except Exception:
            pass
    return ''


def download_archive(url, dest, proxy_url=''):
    if proxy_url:
        proxy_handler = urllib.request.ProxyHandler({'http': proxy_url, 'https': proxy_url})
    else:
        # Explicitly bypass broken system/env proxies on direct fallback attempt
        proxy_handler = urllib.request.ProxyHandler({})
    opener = urllib.request.build_opener(proxy_handler)
    digest = hashlib.sha256()
    total = 0
    req = urllib.request.Request(url, headers={
        'User-Agent': 'ArgosTranslate/1.9',
        'Accept': 'application/octet-stream'
    })
    with opener.open(req, timeout=90) as resp, dest.open('wb') as out:
        while True:
            block = resp.read(256 * 1024)
            if not block:
                break
            total += len(block)
            if total > 120 * 1024 * 1024:
                raise ValueError('Model download exceeds 120 MiB safety limit')
            digest.update(block)
            out.write(block)
    return total, digest.hexdigest()


def verify_model_usable(model_dir):
    try:
        sp_path = model_dir / 'sentencepiece.model'
        ct2_dir = model_dir / 'model'
        bin_path = ct2_dir / 'model.bin'
        if not sp_path.is_file() or not bin_path.is_file():
            return False
        if sp_path.stat().st_size < 64 * 1024 or bin_path.stat().st_size < 16 * 1024 * 1024:
            return False
        import sentencepiece
        import ctranslate2
        # Load via Python wide-char bytes so non-ASCII / Chinese Windows paths never fail in SentencePiece C++
        sp = sentencepiece.SentencePieceProcessor(model_proto=sp_path.read_bytes())
        if sp.get_piece_size() < 1000:
            return False
        try:
            ctranslate2.Translator(str(ct2_dir), device='cpu', compute_type='int8', inter_threads=1, intra_threads=1)
        except Exception:
            prev_cwd = os.getcwd()
            try:
                os.chdir(str(ct2_dir))
                ctranslate2.Translator('.', device='cpu', compute_type='int8', inter_threads=1, intra_threads=1)
            finally:
                os.chdir(prev_cwd)
        return True
    except Exception:
        return False


def find_existing_model(extract_root, root_dir=None):
    if not extract_root.is_dir():
        return None
    if root_dir is not None:
        dep_file = root_dir / 'deployment.json'
        if not dep_file.is_file():
            return None
        try:
            dep = json.loads(dep_file.read_text(encoding='utf-8'))
            if str(dep.get('sha256', '')).lower() != EXPECTED_SHA256:
                return None
        except Exception:
            return None
    candidates = [
        p.parent for p in extract_root.rglob('sentencepiece.model')
        if (p.parent / 'model' / 'model.bin').is_file()
    ]
    if len(candidates) != 1:
        return None
    return candidates[0] if verify_model_usable(candidates[0]) else None


def main():
    parser = argparse.ArgumentParser(description='Download and configure Argos EN->ZH CTranslate2 model.')
    parser.add_argument('--install-dir', required=True, help='Target runtime directory')
    parser.add_argument('--proxy', default='', help='Optional HTTP proxy URL')
    parser.add_argument('--force-download', action='store_true', help='Re-download even if model exists')
    args = parser.parse_args()

    root = Path(args.install_dir).resolve()
    root.mkdir(parents=True, exist_ok=True)
    extract_root = root / 'model-package'

    existing = None if args.force_download else find_existing_model(extract_root, root)
    total_bytes = 0
    unpacked_bytes = 0
    sha256_hex = EXPECTED_SHA256

    if existing is None:
        import shutil
        archive = root / f'translate-en_zh-1_9.argosmodel.tmp-{os.getpid()}'
        staging_root = root / f'model-package.staging-{os.getpid()}'
        backup_root = root / f'model-package.old-{os.getpid()}'
        try:
            proxy_url = detect_proxy(args.proxy)
            downloaded = False
            attempts = [proxy_url, ''] if proxy_url else ['']
            attempt_errors = []
            for candidate_proxy in attempts:
                try:
                    archive.unlink(missing_ok=True)
                    total_bytes, sha256_hex = download_archive(MODEL_URL, archive, candidate_proxy)
                    downloaded = True
                    break
                except Exception as err:
                    label = f'proxy={candidate_proxy}' if candidate_proxy else 'direct'
                    attempt_errors.append(f'{label}: {err}')
            if not downloaded:
                raise RuntimeError(f'Failed to download model from {MODEL_URL} ({"; ".join(attempt_errors)})')

            if sha256_hex.lower() != EXPECTED_SHA256:
                raise ValueError(f'SHA-256 mismatch: expected {EXPECTED_SHA256}, got {sha256_hex}')

            if staging_root.exists():
                shutil.rmtree(staging_root, ignore_errors=True)
            staging_root.mkdir(parents=True, exist_ok=True)

            with zipfile.ZipFile(archive) as pkg:
                entries = pkg.infolist()
                unpacked_bytes = sum(e.file_size for e in entries)
                if unpacked_bytes > 256 * 1024 * 1024:
                    raise ValueError('Unpacked model exceeds 256 MiB safety limit')
                for entry in entries:
                    target = (staging_root / entry.filename).resolve()
                    if not target.is_relative_to(staging_root):
                        raise ValueError('Archive entry escapes model directory')
                pkg.extractall(staging_root)

            staged_model = find_existing_model(staging_root)
            if staged_model is None:
                raise RuntimeError('Expected exactly one unpacked CTranslate2 model and SentencePiece tokenizer')
            rel_model = staged_model.relative_to(staging_root)

            # Atomic swap: existing model-package stays completely intact unless staging succeeded
            had_old = extract_root.exists()
            moved_old = False
            try:
                if backup_root.exists():
                    shutil.rmtree(backup_root, ignore_errors=True)
                if had_old:
                    extract_root.rename(backup_root)
                    moved_old = True
                staging_root.rename(extract_root)
            except Exception:
                if moved_old and backup_root.exists() and not extract_root.exists():
                    try:
                        backup_root.rename(extract_root)
                    except Exception:
                        pass
                raise
            if moved_old and backup_root.exists():
                shutil.rmtree(backup_root, ignore_errors=True)
            existing = extract_root / rel_model
        finally:
            archive.unlink(missing_ok=True)
            if staging_root.exists():
                shutil.rmtree(staging_root, ignore_errors=True)
    else:
        unpacked_bytes = sum(f.stat().st_size for f in existing.rglob('*') if f.is_file())

    receipt = {
        'source': MODEL_URL,
        'sha256': sha256_hex,
        'downloadBytes': total_bytes,
        'unpackedBytes': unpacked_bytes,
        'modelRoot': str(existing),
        'python': str(root / 'venv' / 'Scripts' / 'python.exe'),
        'resourceHost': str(root / 'ResourceHost.exe'),
        'worker': str(root / 'translation-worker.py'),
        'cpuHardLimitPercent': 25.0,
        'jobMemoryFraction': 0.05
    }
    receipt_path = root / 'deployment.json'
    receipt_tmp = root / f'deployment.json.tmp-{os.getpid()}'
    receipt_tmp.write_text(json.dumps(receipt, indent=2) + '\n', encoding='utf-8')
    os.replace(receipt_tmp, receipt_path)
    print(json.dumps(receipt, ensure_ascii=False))


if __name__ == '__main__':
    main()
