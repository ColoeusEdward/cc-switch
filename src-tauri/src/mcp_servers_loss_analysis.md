# Codex MCP 配置丢失问题分析报告

## 问题现象
切换 Codex provider 后，`~/.codex/config.toml` 中的 `[mcp_servers]` 表被清空，导致所有 MCP 服务器配置丢失。

## 根本原因

### 架构迁移不完整
v3.7.0 进行了 MCP 配置的架构重构：
- **旧架构**: 配置存储在 `MultiAppConfig.mcp.codex` (内存结构)
- **新架构**: 配置存储在数据库的统一表 `config.mcp.servers` 中

但是 `sync_enabled_to_codex()` 函数**未更新**，仍然从旧结构读取数据。

### 问题代码位置

**src-tauri/src/mcp/codex.rs:286-293**
```rust
pub fn sync_enabled_to_codex(config: &MultiAppConfig) -> Result<(), AppError> {
    if !should_sync_codex_mcp() {
        return Ok(());
    }
    use toml_edit::{Item, Table};

    // ❌ 问题：从旧的 config.mcp.codex 收集数据
    let enabled = collect_enabled_servers(&config.mcp.codex);  // 👈 这里读取的是空结构
    
    // ... 后续用空的 enabled 重写整个 mcp_servers 表
}
```

### 调用链分析

切换 provider 时的调用流程：

```
switch_provider()
  ↓
switch_normal()
  ↓
live::write_provider_to_live()  // 重写 ~/.codex/config.toml
  ↓
McpService::sync_enabled_for_app(&AppType::Codex)  // ✅ 正确：从数据库读取
  ↓
sync_server_to_app_no_config()
  ↓
mcp::sync_single_server_to_codex()  // ✅ 正确：单个服务器同步
```

**但是**，某些代码路径可能仍在调用废弃的 `sync_enabled_to_codex()`：

1. **lib.rs:55** - 作为公共 API 导出
2. **mcp/mod.rs:28** - 在模块中导出
3. **services/config.rs:174** - 注释明确指出了问题

### 代码证据

**services/config.rs:174 的注释**已经识别了这个问题：
```rust
// sync_enabled_to_codex 使用旧的 config.mcp.codex 结构，在新架构中为空
// MCP 的启用/禁用应通过 McpService::toggle_app 进行
```

**services/provider/mod.rs:3233** 切换后的 MCP 同步使用的是正确的方法：
```rust
// 正确的调用
if let Err(err) = McpService::sync_enabled_for_app(state, &app_type) {
    log::warn!("切换供应商后重投影 {app_type:?} MCP 失败: {err}");
}
```

## 问题触发条件

经过完整的代码审计，问题的真实触发场景已经明确：

### ✅ 正常流程（不会丢失）

切换 provider 的正常流程：
```
ProviderService::switch_provider()
  ↓
switch_normal()
  ↓
write_live_with_common_config()  // 写入 live 配置
  ↓
McpService::sync_enabled_for_app(&app_type)  // ✅ 正确：从数据库读取并同步
```

这个流程**不会导致丢失**，因为：
1. `write_live_with_common_config()` 写入新的 provider 配置到 `~/.codex/config.toml`
2. **此时 `[mcp_servers]` 表被完全覆盖**（因为 live 配置是完整重写的）
3. 之后立即调用 `McpService::sync_enabled_for_app()` 从数据库重新投影 MCP 配置

### ❌ 问题流程（会丢失）

**关键发现**：`sync_enabled_to_codex()` 虽然已废弃，但**未找到任何直接调用**。

但是，存在一个潜在的**时序窗口问题**：

```rust
// services/provider/mod.rs:3233
// 切换重写了目标应用的 live，只重投影该应用的 MCP
if let Err(err) = McpService::sync_enabled_for_app(state, &app_type) {
    log::warn!("切换供应商后重投影 {app_type:?} MCP 失败（将在下次同步时自愈）: {err}");
    // ⚠️ 注意：这里只是警告，不会阻断切换
}
```

**如果 MCP 重投影失败**（错误被降级为警告），就会导致：
1. ✅ Provider 切换成功
2. ✅ 新的 `config.toml` 写入成功（但不包含 `[mcp_servers]`）
3. ❌ MCP 重投影失败（被捕获并记为警告）
4. **结果**：配置文件中没有 `[mcp_servers]` 表

### 可能导致 MCP 重投影失败的原因

1. **数据库读取失败**: `state.db.get_all_mcp_servers()` 出错
2. **TOML 写入失败**: 
   - 配置文件权限问题
   - 磁盘空间不足
   - 并发写入冲突
3. **TOML 解析失败**: 
   - 用户手工编辑了格式错误的 TOML
   - 文件在写入过程中被外部程序修改
4. **`upsert_mcp_server_table()` 内部错误**:
   - 现有的 `mcp_servers` 是非表类型（PR #5811 已修复 panic，但可能仍有边缘情况）

## 修复方案

### ✅ 真正需要的修复

基于代码审计结果，问题**不是** `sync_enabled_to_codex()` 被错误调用（实际上没有任何地方调用它），而是 **MCP 重投影失败被静默处理**。

#### 1. 增强错误处理和日志（立即修复）

**位置**: `services/provider/mod.rs:3233`

```rust
// 当前代码（错误被降级为警告）
if let Err(err) = McpService::sync_enabled_for_app(state, &app_type) {
    log::warn!("切换供应商后重投影 {app_type:?} MCP 失败（将在下次同步时自愈）: {err}");
}

// ✅ 改进方案：详细记录失败原因
if let Err(err) = McpService::sync_enabled_for_app(state, &app_type) {
    log::error!(
        "切换 {} 供应商后 MCP 重投影失败，配置文件中可能缺少 [mcp_servers]：{:?}",
        app_type.as_str(),
        err
    );
    // 记录调试信息：数据库中有多少个启用的服务器
    if let Ok(servers) = state.db.get_all_mcp_servers() {
        let codex_enabled = servers.values().filter(|s| s.apps.codex).count();
        log::error!("数据库中有 {} 个 Codex MCP 服务器应该被同步", codex_enabled);
    }
}
```

#### 2. 增强 `upsert_mcp_server_table` 的错误处理

**位置**: `mcp/codex.rs:357-380`

```rust
fn upsert_mcp_server_table(
    doc: &mut toml_edit::DocumentMut,
    id: &str,
    table: toml_edit::Table,
) -> Result<(), AppError> {
    if doc
        .get_mut("mcp_servers")
        .and_then(toml_edit::Item::as_table_like_mut)
        .is_none()
    {
        if doc.get("mcp_servers").is_some_and(|item| !item.is_none()) {
            log::warn!("config.toml 的 mcp_servers 不是表，已重置为空表");
        }
        doc["mcp_servers"] = toml_edit::table();
    }
    
    // ✅ 添加详细的错误上下文
    let servers = doc
        .get_mut("mcp_servers")
        .and_then(toml_edit::Item::as_table_like_mut)
        .ok_or_else(|| {
            AppError::McpValidation(format!(
                "无法获取 mcp_servers 表用于插入服务器 '{}'。当前值类型: {:?}",
                id,
                doc.get("mcp_servers").map(|item| {
                    if item.is_table() { "table" }
                    else if item.is_array() { "array" }
                    else if item.is_str() { "string" }
                    else if item.is_integer() { "integer" }
                    else if item.is_none() { "none" }
                    else { "other" }
                })
            ))
        })?;
    
    servers.insert(id, toml_edit::Item::Table(table));
    Ok(())
}
```

#### 3. 添加重试机制

**位置**: `services/mcp.rs` - 在 `sync_server_to_app_no_config` 中添加

```rust
fn sync_server_to_app_no_config(server: &McpServer, app: &AppType) -> Result<(), AppError> {
    match app {
        AppType::Codex => {
            // ✅ 添加重试逻辑
            let mut last_err = None;
            for attempt in 1..=3 {
                match mcp::sync_single_server_to_codex(&Default::default(), &server.id, &server.server) {
                    Ok(_) => return Ok(()),
                    Err(e) if attempt < 3 => {
                        log::warn!("MCP 同步到 Codex 失败（尝试 {}/3）: {}", attempt, e);
                        last_err = Some(e);
                        std::thread::sleep(std::time::Duration::from_millis(100));
                    }
                    Err(e) => {
                        last_err = Some(e);
                    }
                }
            }
            Err(last_err.unwrap())
        }
        // ... 其他应用类型
    }
}
```

#### 4. 清理废弃函数（长期）

虽然 `sync_enabled_to_codex()` 当前未被调用，但应该明确标记为废弃：

```rust
#[deprecated(
    since = "3.7.0",
    note = "此函数使用旧的 config.mcp.codex 结构（已废弃）。请使用 McpService::sync_enabled_for_app() 代替。"
)]
pub fn sync_enabled_to_codex(config: &MultiAppConfig) -> Result<(), AppError> {
    // 保持现有实现，但添加警告
    log::warn!(
        "sync_enabled_to_codex() 已废弃且从旧结构读取数据。\
         在 v3.7.0+ 架构中 config.mcp.codex 为空，此调用将清空配置文件。\
         请使用 McpService::sync_enabled_for_app() 代替。"
    );
    
    // 直接返回错误，拒绝执行
    Err(AppError::Message(
        "sync_enabled_to_codex() 已废弃，请使用 McpService::sync_enabled_for_app()".to_string()
    ))
}
```

## 验证方法

### 查找潜在的错误调用
```bash
# 查找所有直接调用 sync_enabled_to_codex 的地方
grep -r "sync_enabled_to_codex" --include="*.rs" src-tauri/src/
```

### 测试场景
1. **切换前**: 确认 `~/.codex/config.toml` 中有 MCP 服务器配置
2. **执行切换**: 切换到不同的 Codex provider
3. **切换后**: 验证 `[mcp_servers]` 表是否保留

### 日志追踪
在以下位置添加日志：
- `sync_enabled_to_codex()` 开头：记录是否被调用
- `collect_enabled_servers()` 返回后：记录收集到的服务器数量
- `McpService::sync_enabled_for_app()` 中：记录正确的同步路径

## PR #5811 的修复范围

PR #5811 修复的是：
- ✅ 非表类型的 `mcp_servers` 值导致的 panic
- ✅ 内联表格式导致删除失败
- ✅ 各种配置文件格式错误的容错处理

但**未修复**的是：
- ❌ `sync_enabled_to_codex()` 从错误的数据源读取（旧架构）
- ❌ 该函数在新架构下总是读取空数据并清空配置文件

## 建议的修复步骤

1. **立即**: 将 `sync_enabled_to_codex()` 标记为 `#[deprecated]`
2. **短期**: 审计所有调用点，确保都使用 `McpService::sync_enabled_for_app()`
3. **中期**: 从公共 API 中移除该函数的导出
4. **长期**: 在 v4.0 完全删除该函数

## 相关文件

- `src-tauri/src/mcp/codex.rs`: 问题函数所在位置
- `src-tauri/src/services/mcp.rs`: 正确的 MCP 服务实现
- `src-tauri/src/services/provider/mod.rs`: 切换流程调用点
- `src-tauri/src/services/config.rs`: 已识别问题的注释

## 总结

### 问题的真实原因

经过完整的代码审计，问题**不是** `sync_enabled_to_codex()` 被错误调用（代码审计显示无任何调用），而是：

**MCP 重投影失败被静默吞掉，导致配置文件缺失 `[mcp_servers]` 表**

#### 关键证据

1. **services/provider/mod.rs:3233** - 错误被降级为警告：
   ```rust
   if let Err(err) = McpService::sync_enabled_for_app(state, &app_type) {
       log::warn!("切换供应商后重投影 {app_type:?} MCP 失败（将在下次同步时自愈）: {err}");
       // ⚠️ 不会阻断切换，用户看到"切换成功"但 MCP 配置丢失
   }
   ```

2. **写入流程**: 
   - `write_live_with_common_config()` **完整重写** `~/.codex/config.toml`
   - 新写入的配置**不包含** `[mcp_servers]`（因为来自 provider 的存储配置）
   - 依赖后续的 `McpService::sync_enabled_for_app()` 从数据库重新投影
   - 如果投影失败，`[mcp_servers]` 就永久丢失

3. **PR #5811 的修复范围**:
   - ✅ 修复了 TOML 操作时的 panic
   - ✅ 增强了容错性
   - ❌ 但未解决投影失败被静默吞掉的问题

### 可能的失败场景

1. **TOML 格式问题**: 用户手工编辑后格式错误
2. **并发写入冲突**: 多个进程同时修改配置文件
3. **文件权限问题**: 无法写入 `~/.codex/config.toml`
4. **数据库问题**: `get_all_mcp_servers()` 失败
5. **边缘情况**: `upsert_mcp_server_table()` 遇到未预期的 TOML 结构

### 为什么用户会遇到这个问题

虽然代码有容错逻辑，但：
- 错误只是 `log::warn!()`，不会显示给用户
- 用户看到"切换成功"的提示
- 实际上 MCP 配置已经丢失
- 下次打开 Codex 时，所有 MCP 服务器消失

### 与 PR #5811 的关系

PR #5811 **已经修复了大部分 panic 路径**，但留下的问题是：
- 修复后的代码在遇到异常时**返回错误**而不是 panic
- 但这些错误在切换流程中**被捕获并降级为警告**
- 用户无法感知到 MCP 同步失败

## 下一步行动

### 立即可做的调试步骤

1. **检查日志**: 查找包含 "MCP 失败" 或 "mcp_servers" 的警告/错误日志
2. **检查数据库**: 确认 `get_all_mcp_servers()` 返回的数据是否正确
3. **手动触发同步**: 使用 MCP 管理界面的"从所有应用导入"功能
4. **验证文件权限**: 确认 `~/.codex/config.toml` 可写

### 建议的修复优先级

1. **P0 (立即)**: 增强错误日志，详细记录 MCP 同步失败的原因
2. **P1 (短期)**: 在 UI 中显示 MCP 同步失败的警告
3. **P2 (中期)**: 添加重试机制和自动恢复
4. **P3 (长期)**: 废弃 `sync_enabled_to_codex()` 函数，清理技术债务

### 临时解决方案（给用户）

如果遇到 MCP 配置丢失：
1. 打开 CC Switch 的 MCP 管理界面
2. 点击"从所有应用导入"按钮
3. 数据库中的配置会重新投影到 `~/.codex/config.toml`
4. 切换回 Codex provider 查看配置是否恢复
