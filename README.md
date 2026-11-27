<p align="center">
  <img src="./docs/images/offline-architecture.png" alt="Antigravity Offline Translator Architecture" width="100%" />
</p>

<h1 align="center">Antigravity Offline Translator</h1>

<p align="center">
  <img src="https://img.shields.io/badge/Platform-Windows%2010%20%2F%2011%20(x64)-0078D6?style=flat-square&logo=windows" alt="Windows 10/11" />
  <img src="https://img.shields.io/badge/Engine-CTranslate2%20int8-4CC38A?style=flat-square" alt="CTranslate2 int8" />
  <img src="https://img.shields.io/badge/Sandbox-Windows%20JobObject%20(%E2%89%A425%25%20CPU)-F5A623?style=flat-square" alt="Windows JobObject" />
  <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" />
</p>

面向 **[antigravity-plus](https://github.com/derrickLL/antigravity-plus)** 的可选本地离线英译中神经机器翻译（NMT）扩展包，也可作为任何桌面 AI 工具的通用低开销本地离线翻译后端。

> **是否需要安装本仓库？**
> - 如果你的电脑日常保持联网，**仅安装 `antigravity-plus` 主仓库即可**（主仓库自带高速在线多路翻译与自动故障切换，零 Python 依赖、开箱即用）。
> - 如果你需要在**完全断网、纯内网隔离或所有在线翻译通道均不可用**的环境下继续实时翻译 AI 的英文思考过程（Thought）与会话标题，安装本扩展包即可自动激活断网离线兜底。

---

## 一、核心特性一览

<table>
  <thead>
    <tr>
      <th width="28%" align="left">核心机制</th>
      <th width="20%" align="center">资源 / 安全指标</th>
      <th width="52%" align="left">技术说明</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><strong>按需唤醒与零常驻</strong></td>
      <td align="center"><code>0 MB</code> 平时占用</td>
      <td>仅在在线通道不可用或切至离线模式时拉起，空闲 3 分钟后自动销毁进程释放全部内存</td>
    </tr>
    <tr>
      <td><strong>JobObject 内核硬限流</strong><br/><code>ResourceHost.exe</code></td>
      <td align="center"><code>CPU ≤ 25%</code><br/><code>RAM ≤ max(5%, 800M)</code></td>
      <td><code>BelowNormal</code> 调度优先级 + <code>KILL_ON_JOB_CLOSE</code> 杜绝僵尸进程；非阻塞 <code>stderr</code> 队列彻底防止未消费管道死锁</td>
    </tr>
    <tr>
      <td><strong>CTranslate2 int8 推理</strong><br/><code>translation-worker.py</code></td>
      <td align="center"><code>~70 MB</code> 模型包<br/><code>SHA-256</code> 验签</td>
      <td>基于 Argos Translate <code>translate-en_zh-1_9</code>，内存直读 SentencePiece 字节兼容中文路径，完整保护 <code>[C0]</code> / <code>[P0]</code> 占位符</td>
    </tr>
    <tr>
      <td><strong>安全原子重装与白名单卸载</strong></td>
      <td align="center"><code>100%</code> 零误删</td>
      <td>重装先在临时目录验签后再原子替换（断网不毁旧模型）；卸载校验 <code>deployment.json</code> 且仅清理白名单产物，保留同目录其他文件</td>
    </tr>
  </tbody>
</table>

---

## 二、环境要求

- **操作系统**：Windows 10 / Windows 11 (x64)
- **Python**：已安装 Python 3.9 ~ 3.13 且加入系统 `PATH`（无需安装 Visual Studio，C# 资源宿主使用 Windows 系统自带 `.NET Framework csc.exe` 自动编译）
- **首次安装网络**：首次运行安装脚本需联网拉取 `ctranslate2`、`sentencepiece` 与约 70MB 模型权重包（支持自动识别系统 HTTP 代理并忽略不支持的 `socks=` 条目）；安装完成后运行阶段 100% 纯离线（`HF_HUB_OFFLINE=1`）。

---

## 三、一键安装与卸载

### 一键安装
双击仓库根目录的 **`Install.cmd`**，或在终端执行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\Install.ps1
```

可选参数：
- `-InstallDir "D:\CustomPath\AntigravityOfflineTranslator"`：指定自定义安装目录（默认安装至 `%LOCALAPPDATA%\AntigravityOfflineTranslator`）。
- `-ProxyUrl "http://127.0.0.1:7897"`：显式指定首次下载模型使用的 HTTP 代理（默认自动探测系统代理并在失败时回退直连）。

### 一键卸载
双击仓库根目录或已安装目录的 **`Uninstall.cmd`**，或执行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\Uninstall.ps1
# 如安装到了自定义目录，可指定 -InstallDir：
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\Uninstall.ps1 -InstallDir "D:\CustomPath\AntigravityOfflineTranslator"
```

> **安全边界**：卸载脚本会先校验目标目录中的 `deployment.json` 部署回执，并仅删除本扩展包创建的 `ResourceHost.exe`、`translation-worker.py`、`venv`、`model-package`、`deployment.json`、`Uninstall.cmd`、`scripts\Uninstall.ps1` 等白名单项；若你在同一目录下存放了其他无关文件，卸载时会完整保留，绝不误删。

---

## 四、与 `antigravity-plus` 联动说明

安装完成后会在目标目录生成 `deployment.json` 回执文件。`antigravity-plus` 在以下任一条件下会自动启用离线兜底：

1. 安装在默认路径 `%LOCALAPPDATA%\AntigravityOfflineTranslator`（自动探测，无需手改配置）；
2. 或在 `%LOCALAPPDATA%\AntigravityPlus\config.json` 中指定自定义路径：

```json
{
  "translation": {
    "mode": "hybrid",
    "offlineRoot": "C:\\Users\\<YourName>\\AppData\\Local\\AntigravityOfflineTranslator"
  }
}
```

也可以在 Antigravity 界面内的 **Antigravity Plus 设置面板**（`Ctrl + Shift + ,`）中随时将翻译模式切换为：

<table>
  <thead>
    <tr>
      <th width="22%" align="center">模式值</th>
      <th width="24%" align="left">面板名称</th>
      <th width="54%" align="left">调度行为</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td align="center"><code>hybrid</code></td>
      <td>混合加速（推荐）</td>
      <td>在线多路通道高速优先，全线不可用或断网时自动唤醒本地离线模型兜底</td>
    </tr>
    <tr>
      <td align="center"><code>online</code></td>
      <td>仅在线</td>
      <td>仅使用在线翻译通道，不触发本地离线子进程（独立在线缓存，不命中旧离线译文）</td>
    </tr>
    <tr>
      <td align="center"><code>offline</code></td>
      <td>仅离线</td>
      <td>强制全程使用本地 CTranslate2 离线模型推理，完全不访问外部网络</td>
    </tr>
  </tbody>
</table>

---

## 五、独立协议调用（供其他工具复用）

读取 `deployment.json` 后，按以下参数启动进程并通过标准输入输出（JSON Lines）通信：

```text
<resourceHost> <python> <worker> <modelRoot>
```

- **启动就绪信号（`stdout` 首行）**：`{"type": "ready", "computeType": "int8", "threads": 4}`
- **发送批量翻译请求（写入 `stdin` 一行 JSON）**：
  ```json
  {"id": 1, "texts": ["Inspecting [C0] token refresh flow."]}
  ```
- **返回翻译结果（`stdout` 一行 JSON）**：
  ```json
  {"id": 1, "texts": ["正在检查[C0]令牌刷新流程。"], "elapsedMs": 115}
  ```
- **资源遥测信号（`stderr`，可选消费）**：`ResourceHost.exe` 会向 `stderr` 输出 JobObject 限额（`limits`）与周期用量（`usage`）JSON；内置非阻塞有界缓冲队列（调用方即使忽略 `stderr` 也不会死锁），如需记录遥测可直接按行读取 `stderr`。

运行自检测试：

```powershell
node .\tests\smoke-test.cjs
```

## License

MIT
