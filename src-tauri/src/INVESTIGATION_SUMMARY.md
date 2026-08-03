# Codex MCP 配置丢失问题调查总结

## 调查请求
用户报告：PR #5811 修复了手工编辑配置文件导致的崩溃和配置丢失问题，但 Codex 修改 `~/.codex/config.toml` 后切换 provider 时 `mcp_servers` 仍然会丢失。

## 调查结论

**问题根源**: MCP 重投影失败被静默处理（错误降级为警告），导致用户看到"切换成功"但实际配置丢失。

**不是** `sync_enabled_to_codex()` 被错误调用（代码审计显示该函数已废弃且无任何调用）。

## 关键发现

### 1. 架构变更（v3.7.0）
- **旧架构**: MCP 配置存储在 `MultiAppConfig.mcp.codex`（内存）
- **新架构**: MCP 配置存储在数据库统一表 `config.mcp.servers`
- **正确的同步方法**: `McpService::sync_enabled_for_app()`（从数据库读取）
- **废弃的方法**: `sync_enabled_to_codex()`（从旧内存结构读取，现在是空的）

### 2. 切换流程分析

正常的 provider 切换流程：

```
ProviderService::switch_provider()
  ↓
switch_normal()
  ↓
write_live_with_common_config()
  └─> 完整重写 ~/.codex/config.toml（不包含 [mcp_servers]）
  ↓
McpService::sync_enabled_for_app(&AppType::Codex)  ← 关键步骤
  └─> 从数据库读取并写入 [mcp_servers] 到配置文件
```

**问题所在**（services/provider/mod.rs:3233）:
```rust
if let Err(err) = McpService::sync_enabled_for_app(state, &app_type) {
    log::warn!("切换供应商后重投影 {app_type:?} MCP 失败（将在下次同步时自愈）: {err}");
    // ⚠️ 错误被吞掉，不会阻断切换，用户无感知
}
```

### 3. 为什么会失败

MCP 重投影可能失败的原因：

1. **TOML 格式问题**: 用户手工编辑后留下格式错误
2. **文件权限问题**: 无法写入配置文件
3. **并发写入冲突**: 多进程同时修改
4. **数据库读取失败**: `get_all_mcp_servers()` 出错
5. **边缘 TOML 结构**: `upsert_mcp_server_table()` 遇到未预期的格式

### 4. PR #5811 的贡献

PR #5811 **已经修复**：
- ✅ 非表类型的 `mcp_servers` 导致的 panic
- ✅ 内联表格式导致删除失败
- ✅ 各种配置文件格式错误的容错处理

PR #5811 **未解决**：
- ❌ MCP 重投影失败被静默吞掉
- ❌ 用户无法感知同步失败
- ❌ 缺乏详细的错误诊断信息

## 证据文件

### 关键代码位置

1. **错误被吞掉的地方**:
   - `src-tauri/src/services/provider/mod.rs:3233`
   - 错误仅记录为 `log::warn!()`

2. **正确的同步实现**:
   - `src-tauri/src/services/mcp.rs:McpService::sync_enabled_for_app()`
   - 从数据库读取并调用单个服务器同步

3. **废弃的函数**:
   - `src-tauri/src/mcp/codex.rs:286:sync_enabled_to_codex()`
   - 从空的 `config.mcp.codex` 读取（已废弃但未标记）

4. **已识别问题的注释**:
   - `src-tauri/src/services/config.rs:174`
   - 明确说明 `sync_enabled_to_codex` 使用旧结构且为空

### 代码审计结果

**未发现任何地方直接调用 `sync_enabled_to_codex()`**

搜索结果：
- `lib.rs:55` - 仅导出，无调用
- `mcp/mod.rs:28` - 仅模块导出，无调用
- `services/config.rs:174` - 仅注释，无调用

所有实际的 MCP 同步都正确使用 `McpService::sync_enabled_for_app()`。

## 修复方案

### 立即修复（P0）

1. **增强错误日志**: 
   - 将 `log::warn!()` 改为 `log::error!()`
   - 添加详细的诊断信息（数据库状态、失败的服务器 ID）
   - 提示用户恢复方法

2. **增强 TOML 操作错误上下文**:
   - 在 `upsert_mcp_server_table()` 中报告当前值的类型
   - 在 `sync_single_server_to_codex()` 中每步添加错误上下文

### 短期改进（P1）

3. **UI 层面的错误提示**:
   - 在前端显示 MCP 同步失败的警告
   - 提供"重新同步"按钮

4. **添加完整性验证**:
   - 新增 `McpService::verify_sync_integrity()` 函数
   - 在切换后验证配置文件内容

### 长期改进（P2-P3）

5. **标记废弃函数**:
   - 给 `sync_enabled_to_codex()` 添加 `#[deprecated]` 属性
   - 如果被调用则返回错误而不是静默执行

6. **添加重试机制**:
   - MCP 同步失败时自动重试 2-3 次
   - 指数退避

7. **清理技术债务**:
   - v4.0 完全移除 `sync_enabled_to_codex()`
   - 从公共 API 中移除导出

## 用户临时解决方案

如果遇到 MCP 配置丢失：

1. 打开 CC Switch 的 MCP 管理界面
2. 点击"从所有应用导入"按钮
3. 数据库中的配置会重新投影到 `~/.codex/config.toml`
4. 切换回 Codex provider 查看配置是否恢复

或者：
```bash
# 手动触发 MCP 同步（如果有命令行工具）
cc-switch mcp sync --app codex
```

## 相关文件

- 📄 `mcp_servers_loss_analysis.md` - 详细分析报告
- 📄 `mcp_sync_fix.patch.md` - 具体修复补丁
- 📂 调查涉及的源文件：
  - `src-tauri/src/services/provider/mod.rs`
  - `src-tauri/src/services/mcp.rs`
  - `src-tauri/src/mcp/codex.rs`
  - `src-tauri/src/codex_config.rs`

## 下一步

1. ✅ 已完成代码审计
2. ✅ 已识别根本原因
3. ✅ 已编写修复补丁
4. ⏭️ 待实施：应用补丁并测试
5. ⏭️ 待验证：在实际环境中重现并验证修复

## 总结

PR #5811 的修复是正确且有效的，它防止了 panic 并增强了容错性。但遗留的问题是：
- 修复后的代码在遇到异常时**返回错误**（这是对的）
- 但这些错误在切换流程中**被捕获并降级为警告**（这导致用户无感知）
- 用户看到"切换成功"，但实际上 MCP 配置已丢失

解决方案不是修改 PR #5811 的修复逻辑，而是：
- 增强错误的可见性和诊断信息
- 在 UI 层面提示用户
- 添加自动恢复机制

---

**调查人员**: Claude (Opus 4.8)
**调查时间**: 2026-08-03
**调查方法**: 代码审计、调用链追踪、架构分析
