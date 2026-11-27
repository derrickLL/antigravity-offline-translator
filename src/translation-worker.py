import json
import os
from pathlib import Path
import re
import sys
import time

for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, 'reconfigure'):
        try:
            _stream.reconfigure(encoding='utf-8', errors='replace')
        except Exception:
            pass
if hasattr(sys.stdin, 'reconfigure'):
    try:
        sys.stdin.reconfigure(encoding='utf-8', errors='replace')
    except Exception:
        pass

THREADS = min(4, max(2, (os.cpu_count() or 4) // 4))
os.environ['OMP_NUM_THREADS'] = str(THREADS)
os.environ['OPENBLAS_NUM_THREADS'] = '1'
os.environ['MKL_NUM_THREADS'] = '1'
os.environ['CT2_VERBOSE'] = '0'
os.environ['CT2_PACKED_GEMM'] = '0'

import ctranslate2
import sentencepiece

def load_models(model_root: Path):
    sp_path = model_root / 'sentencepiece.model'
    ct2_dir = model_root / 'model'
    # Read via Python wide-char I/O so Chinese/non-ASCII Windows paths never fail in SentencePiece C++
    sp_proc = sentencepiece.SentencePieceProcessor(model_proto=sp_path.read_bytes())
    try:
        ct2_tr = ctranslate2.Translator(
            str(ct2_dir),
            device='cpu',
            compute_type='int8',
            inter_threads=1,
            intra_threads=THREADS
        )
    except Exception:
        prev_cwd = os.getcwd()
        try:
            os.chdir(str(ct2_dir))
            ct2_tr = ctranslate2.Translator(
                '.',
                device='cpu',
                compute_type='int8',
                inter_threads=1,
                intra_threads=THREADS
            )
        finally:
            os.chdir(prev_cwd)
    return sp_proc, ct2_tr


root = Path(sys.argv[1]).resolve()
tokenizer, translator = load_models(root)

SPLIT_RE = re.compile(r'(?<=[.!?])\s+(?=[A-Z\["])')
CJK_SPACE_RE = re.compile(r'(?<=[\u3400-\u9fff，。！？；：、（）《》“”])\s+(?=[\u3400-\u9fff，。！？；：、（）《》“”])')
SPACE_BEFORE_PUNCT_RE = re.compile(r'\s+([，。！？；：、）》”])')
SPACE_AFTER_PUNCT_RE = re.compile(r'([（《“])\s+')


def clean_decoded(text):
    text = text.replace('\u2581', ' ').strip()
    text = SPACE_BEFORE_PUNCT_RE.sub(r'\1', text)
    text = SPACE_AFTER_PUNCT_RE.sub(r'\1', text)
    text = CJK_SPACE_RE.sub('', text)
    return text


def translate_texts(texts):
    plan = []
    all_token_slices = []
    for text in texts:
        prose = re.sub(r'\[(?:C|P)\d+\]', ' ', text)
        if not re.search(r'[A-Za-z]{3}', prose) or re.search(r'[\u3400-\u9fff]', prose):
            plan.append(('passthrough', text))
            continue
        leading = text[:len(text) - len(text.lstrip())]
        trailing = text[len(text.rstrip()):]
        chunks = [c for c in SPLIT_RE.split(text.strip()) if c]
        indices = []
        for chunk in chunks:
            tokens = tokenizer.encode(chunk, out_type=str)
            start = 0
            while start < len(tokens):
                end = min(len(tokens), start + 224)
                # Avoid splitting a [C0]/[P0] placeholder across slice boundaries.
                if end < len(tokens):
                    probe_back = max(start + 1, end - 8)
                    for idx in range(end - 1, probe_back - 1, -1):
                        if '[' in tokens[idx] and ']' not in ''.join(tokens[idx:end]):
                            end = idx
                            break
                if end <= start:
                    end = min(len(tokens), start + 224)
                indices.append(len(all_token_slices))
                all_token_slices.append(tokens[start:end])
                start = end
        plan.append(('translate', leading, trailing, indices))

    decoded_slices = []
    if all_token_slices:
        results = translator.translate_batch(
            all_token_slices,
            beam_size=2,
            repetition_penalty=1.2,
            no_repeat_ngram_size=3,
            max_decoding_length=384
        )
        decoded_slices = [clean_decoded(tokenizer.decode(r.hypotheses[0])) for r in results]

    outputs = []
    for item in plan:
        if item[0] == 'passthrough':
            outputs.append(item[1])
        else:
            _, leading, trailing, indices = item
            joined = ''.join(decoded_slices[i] for i in indices)
            outputs.append(leading + clean_decoded(joined) + trailing)
    return outputs


print(json.dumps({'type': 'ready', 'computeType': 'int8', 'threads': THREADS}), flush=True)
while True:
    request = None
    try:
        line = sys.stdin.readline()
        if not line:
            break
        if not line.strip():
            continue
        request = json.loads(line)
        texts = request['texts']
        if (not isinstance(texts, list) or len(texts) > 80 or
                not all(isinstance(t, str) for t in texts) or
                sum(len(text) for text in texts) > 24000):
            raise ValueError('Request exceeds translation limits')
        started = time.monotonic()
        translated = translate_texts(texts)
        print(json.dumps({
            'id': request['id'],
            'texts': translated,
            'elapsedMs': round((time.monotonic() - started) * 1000)
        }, ensure_ascii=False), flush=True)
    except Exception as error:
        print(json.dumps({
            'id': request.get('id') if isinstance(request, dict) else None,
            'error': f'{type(error).__name__}: {str(error)[:200]}'
        }, ensure_ascii=False), flush=True)
