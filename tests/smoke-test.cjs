'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { spawn } = require('node:child_process');
const readline = require('node:readline');

function resolveDeploymentPath() {
    let explicitDir = '';
    for (let i = 2; i < process.argv.length; i++) {
        if (process.argv[i] === '--install-dir' && process.argv[i + 1]) {
            explicitDir = process.argv[++i];
            break;
        } else if (!process.argv[i].startsWith('-')) {
            explicitDir = process.argv[i];
            break;
        }
    }
    if (explicitDir) {
        const explicitDeploy = path.join(path.resolve(explicitDir), 'deployment.json');
        if (!fs.existsSync(explicitDeploy)) {
            throw new Error(`Explicit --install-dir deployment.json not found: ${explicitDeploy}`);
        }
        return explicitDeploy;
    }
    const candidates = [
        process.env.AGY_OFFLINE_TRANSLATOR_DIR ? path.join(path.resolve(process.env.AGY_OFFLINE_TRANSLATOR_DIR), 'deployment.json') : '',
        path.join(process.env.LOCALAPPDATA || path.join(os.homedir(), 'AppData', 'Local'), 'AntigravityOfflineTranslator', 'deployment.json')
    ].filter(Boolean);
    for (const candidate of candidates) {
        if (fs.existsSync(candidate)) return candidate;
    }
    return null;
}

async function main() {
    const deployPath = resolveDeploymentPath();
    if (!deployPath) {
        console.log('SKIP: Offline translator is not deployed on this machine yet.');
        return;
    }
    const deploy = JSON.parse(fs.readFileSync(deployPath, 'utf8'));
    assert.ok(fs.existsSync(deploy.resourceHost), 'ResourceHost.exe must exist');
    assert.ok(fs.existsSync(deploy.python), 'venv python.exe must exist');
    assert.ok(fs.existsSync(deploy.worker), 'translation-worker.py must exist');
    assert.ok(fs.existsSync(path.join(deploy.modelRoot, 'sentencepiece.model')), 'sentencepiece.model must exist');

    const child = spawn(deploy.resourceHost, [deploy.python, deploy.worker, deploy.modelRoot], {
        windowsHide: true,
        stdio: ['pipe', 'pipe', 'pipe'],
        env: { ...process.env, PYTHONIOENCODING: 'utf-8', PYTHONDONTWRITEBYTECODE: '1', HF_HUB_OFFLINE: '1' }
    });

    try {
        let sawLimits = false;
        readline.createInterface({ input: child.stderr }).on('line', line => {
            try {
                const msg = JSON.parse(line);
                if (msg.type === 'limits' && msg.cpuPercent === 25) sawLimits = true;
            } catch {}
        });

        const outRl = readline.createInterface({ input: child.stdout });
        const lines = outRl[Symbol.asyncIterator]();
        const nextLineWithTimeout = (label, timeoutMs = 25000) => Promise.race([
            lines.next(),
            new Promise((_, reject) => setTimeout(() => reject(new Error(`Timeout waiting for ${label}`)), timeoutMs).unref?.())
        ]);

        const readyRaw = await nextLineWithTimeout('worker ready signal', 25000);
        if (readyRaw.done || !readyRaw.value) throw new Error('Worker exited before emitting ready signal');
        const ready = JSON.parse(readyRaw.value);
        assert.equal(ready.type, 'ready');
        assert.equal(ready.computeType, 'int8');

        child.stdin.write(JSON.stringify({
            id: 42,
            texts: [
                'Inspecting [C0] token refresh flow in [P0].',
                '中文段落直接透传不重复翻译'
            ]
        }) + '\n');

        const replyRaw = await nextLineWithTimeout('translation response', 25000);
        if (replyRaw.done || !replyRaw.value) throw new Error('Worker exited before emitting translation response');
        const reply = JSON.parse(replyRaw.value);
        assert.equal(reply.id, 42);
        assert.equal(reply.texts.length, 2);
        assert.match(reply.texts[0], /\[C0\]/);
        assert.match(reply.texts[0], /\[P0\]/);
        assert.match(reply.texts[0], /[\u3400-\u9fff]/);
        assert.equal(reply.texts[1], '中文段落直接透传不重复翻译');
        assert.ok(sawLimits, 'ResourceHost should emit Windows JobObject CPU/Memory limits');

        console.log('PASS: Offline translator smoke test succeeded:', reply.texts[0]);
    } finally {
        child.kill();
    }
}

main().catch(err => {
    console.error('FAIL:', err);
    process.exitCode = 1;
});
