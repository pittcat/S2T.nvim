# S2T.nvim API Key 读取问题分析报告

## 结论

本次问题的核心不在 DeepSeek 请求流程本身，而在 **DeepSeek API key 的读取来源不透明且存在覆盖链路**。

当前代码存在两个关键点：

1. `credentials.json` 中的 `deepseek.apiKey` 会被读取，但之后可能被环境变量再次覆盖。
2. 用户配置里的 `credentials_path` 字段当前没有被正式消费，容易让人误以为插件一定使用了该路径。

这会导致一个结果：`credentials.json` 里明明是正确的 key，但运行时真正用于请求的 key 可能来自别处，最终表现为 DeepSeek 鉴权失败。

## 现象

问题现象是：

- 录音和豆包转写正常。
- 按 `p` 进入 DeepSeek polish 后，状态窗会打开。
- 随后 DeepSeek 请求失败，错误表现为 `Authentication Fails` 或 `api key is invalid`。
- 从 UI 角度看，像是 polish 失败或弹窗异常；但从日志链路看，真正失败点在鉴权阶段。

## 已确认的证据

### 1. `credentials.json` 中确实配置了 DeepSeek key

文件 [credentials.json](/Users/pittcat/.local/share/nvim/s2t/credentials.json#L5) 中存在：

```json
"deepseek": {
  "apiKey": "...",
  "model": "deepseek-coder",
  "baseUrl": "https://api.deepseek.com/v1"
}
```

说明“完全没有配置 key”不是问题。

### 2. 配置加载顺序允许环境变量覆盖文件中的 key

文件 [config.lua](/Users/pittcat/Dev/lua/S2T.nvim/lua/s2t/config.lua#L107) 到 [config.lua](/Users/pittcat/Dev/lua/S2T.nvim/lua/s2t/config.lua#L112) 的逻辑是：

1. 读取默认配置
2. 读取 `config.json`
3. 读取 `credentials.json`
4. 最后执行 `env_overrides()`

关键代码：

```lua
local cfg = defaults.get()
local file_cfg = load_file(cfg.paths.config_file) or {}
deep_merge(cfg, file_cfg)
local creds_cfg = map_credentials(load_file(cfg.paths.credentials_file))
deep_merge(cfg, creds_cfg)
deep_merge(cfg, env_overrides())
```

这意味着：

- `credentials.json` 不是最终权威来源
- `DEEPSEEK_API_KEY` 或 `S2T_DEEPSEEK_API_KEY` 会覆盖文件中的 `deepseek.apiKey`

### 3. DeepSeek 请求阶段不会再加工 key

文件 [deepseek.lua](/Users/pittcat/Dev/lua/S2T.nvim/lua/s2t/ai/deepseek.lua#L299) 到 [deepseek.lua](/Users/pittcat/Dev/lua/S2T.nvim/lua/s2t/ai/deepseek.lua#L324) 显示：

```lua
local api_key = cfg.deepseek.api_key
...
"Authorization: Bearer " .. api_key,
```

说明请求阶段只是直接取 `cfg.deepseek.api_key` 拼接到请求头中，没有额外转换、裁剪、编码或重写。

因此：

- 如果发送出去的是错的 key，问题一定出在配置来源选择阶段
- 不是 curl 请求构造把 key 改坏了

### 4. `credentials_path` 在当前用户配置中被传入，但没有对应消费链路

文件 [s2t_conf.lua](/Users/pittcat/.space-vim/core/lua/s2t_conf.lua#L17) 到 [s2t_conf.lua](/Users/pittcat/.space-vim/core/lua/s2t_conf.lua#L19)：

```lua
require("s2t").setup({
  credentials_path = M.credentials_path,
```

但插件当前实际读取的是 `cfg.paths.credentials_file`，默认定义见 [defaults.lua](/Users/pittcat/Dev/lua/S2T.nvim/lua/s2t/config/defaults.lua#L11) 到 [defaults.lua](/Users/pittcat/Dev/lua/S2T.nvim/lua/s2t/config/defaults.lua#L19)。

仓库内没有把顶层 `credentials_path` 映射到 `paths.credentials_file` 的逻辑。

这意味着：

- `credentials_path` 这个字段虽然被传入了 `setup()`
- 但当前实现并不保证它会影响最终读取路径
- 用户容易误判“插件一定是从我指定的文件读取的”

## 根因分析

本问题的根因可以拆成两层。

### 根因一：配置源优先级设计导致运行时 key 来源不确定

`credentials.json` 读取后又被环境变量覆盖，且当前日志在问题出现之前并没有明确说明：

- 最终生效的 key 来自哪个来源
- 是否来自环境变量
- 是否来自 `credentials.json`
- 是否来自运行时 `setup()` 参数

这会导致排查时出现“文件里的 key 是对的，但请求还在报 invalid”的认知错位。

### 根因二：`credentials_path` 配置项名与插件内部实际字段不一致

用户侧写的是：

```lua
credentials_path = ...
```

插件内部真正使用的是：

```lua
cfg.paths.credentials_file
```

字段名不一致但没有兼容映射，会放大定位难度。

## 风险与影响

该问题会带来以下风险：

- 用户误以为插件未读取 `credentials.json`
- 用户误以为 DeepSeek 接口本身不稳定
- 用户误以为 polish UI/弹窗逻辑有问题
- 用户切换 key 后问题依旧，因为实际生效的仍然是旧环境变量
- 同一台机器、不同启动方式下，Neovim 可能读到不同 key，导致行为不一致

## 复现条件

满足以下任一条件时，问题可能出现：

1. `credentials.json` 中的 key 正确，但 shell 环境变量里仍残留旧的 `DEEPSEEK_API_KEY`
2. 用户修改了 `credentials.json`，但实际运行时被环境变量覆盖
3. 用户以为 `credentials_path` 已经生效，但插件实际并没有按该字段切换路径

## 建议修复方向

建议按优先级处理。

### 1. 在日志中明确记录 DeepSeek key 的来源

建议记录为：

- `source = env:DEEPSEEK_API_KEY`
- `source = credentials_file`
- `source = setup.paths.credentials_file`
- `source = default`

这样可以直接看出当前请求到底使用了哪一份配置。

### 2. 正式支持 `credentials_path` 到 `paths.credentials_file` 的兼容映射

用户已经在外部配置里使用了 `credentials_path`，插件应主动兼容该字段，避免“配置看起来写了，但其实无效”。

### 3. 在 health check 或启动日志中输出最终生效的 credentials 文件路径

除了输出 key 本身，更重要的是输出：

- 最终文件路径
- 是否存在
- 是否成功读取
- 是否随后被环境变量覆盖

## 当前判断

当前可以确定的是：

- DeepSeek 请求流程本身没有把 key 改坏
- 真实问题发生在“配置读取与覆盖”阶段
- 这是一个配置源优先级和可观测性问题，不是 AI 处理流程逻辑错误

## 附录：关键文件

- [config.lua](/Users/pittcat/Dev/lua/S2T.nvim/lua/s2t/config.lua)
- [defaults.lua](/Users/pittcat/Dev/lua/S2T.nvim/lua/s2t/config/defaults.lua)
- [deepseek.lua](/Users/pittcat/Dev/lua/S2T.nvim/lua/s2t/ai/deepseek.lua)
- [s2t_conf.lua](/Users/pittcat/.space-vim/core/lua/s2t_conf.lua)
- [credentials.json](/Users/pittcat/.local/share/nvim/s2t/credentials.json)
- [debug_log.txt](/Users/pittcat/Dev/lua/S2T.nvim/debug_log.txt)
