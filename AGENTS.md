# AGENTS.md

本仓库的完整开发指引见 `CLAUDE.md`。所有编码 Agent 必须遵守以下强制规则：

## 接收端插件部署规则

- 修改 Claude 接收插件（`lua/s2t/output/claude_plugin/**`）、Pi/OMP 扩展（`receiver/extensions/**`）、Claude receiver hub 安装逻辑或部署脚本（`scripts/install-receiver-plugins.*`）后，先确保测试与校验通过，再执行 `./scripts/install-receiver-plugins.sh` 完成本机 Claude Code 插件与 Pi/OMP 扩展的安装/更新和校验（可再用 `--verify-only` 复核）。若修改了 `receiver/*.go` 或 Go Hub 行为，先执行 `./scripts/build-receiver-hub.sh`。
- 不要再要求用户自己进入 Neovim 执行 `:S2TClaudeUpdate` / `:S2TPiInstall` / `:S2TOmpInstall`；由 Agent 在代码确定无误后直接完成安装部署。
- 脚本安装与 Neovim 安装命令必须共用同一套安装目录、`.s2t-install.json` 所有权标记与密钥策略：更新已有安装时复用 Pi/OMP agent secret（`setup-agent --ensure`），拒绝覆盖非自有目录，刷新 Claude 插件时保留 `agent_secrets`，避免重复安装、无故轮换凭据或两边冲突。
