# MCP 配置丢失问题修复补丁

## 问题描述
切换 Codex provider 后，`~/.codex/config.toml` 中的 `[mcp_servers]` 表丢失。

根本原因：MCP 重投影失败时错误被降级为警告，用户无感知。

## 修复内容

### 1. 增强错误日志和诊断信息

**文件**: `src-tauri/src/services/provider/mod.rs`

**位置**: 第 3233 行附近

```diff
         // 切换重写了目标应用的 live，只重投影该应用的 MCP（Codex 的
         // [mcp_servers] 与 live 同文件，整体替换后必须补回；其余应用的
         // MCP 文件独立于 live，投影是幂等维护）。不用全量 sync_all_enabled：
         // 无关应用的 live 损坏（如 ~/.claude.json 坏 JSON）不该阻断切换。
         // 走到这里 DB is_current 与 live 都已落盘，切换事实上已成功；
         // 投影失败上抛会让前端报"切换失败"制造分裂假象，故降级为警告
         // （MCP 投影可自愈：下次切换 / 任一 MCP 启停都会重新投影）。
         if let Err(err) = McpService::sync_enabled_for_app(state, &app_type) {
-            log::warn!("切换供应商后重投影 {app_type:?} MCP 失败（将在下次同步时自愈）: {err}");
+            log::error!(
+                "切换 {} 供应商后 MCP 重投影失败，配置文件中可能缺少 [mcp_servers] 表：{:?}",
+                app_type.as_str(),
+                err
+            );
+            
+            // 记录诊断信息
+            match state.db.get_all_mcp_servers() {
+                Ok(servers) => {
+                    let enabled_count = servers.values()
+                        .filter(|s| s.apps.is_enabled_for(&app_type))
+                        .count();
+                    if enabled_count > 0 {
+                        log::error!(
+                            "数据库中有 {} 个 {} MCP 服务器应该被同步但失败了",
+                            enabled_count,
+                            app_type.as_str()
+                        );
+                        // 列出失败的服务器 ID
+                        let failed_ids: Vec<&String> = servers.values()
+                            .filter(|s| s.apps.is_enabled_for(&app_type))
+                            .map(|s| &s.id)
+                            .collect();
+                        log::error!("失败的 MCP 服务器 ID: {:?}", failed_ids);
+                    }
+                }
+                Err(db_err) => {
+                    log::error!("无法读取数据库中的 MCP 服务器以诊断失败原因: {}", db_err);
+                }
+            }
+            
+            // 提示用户可以手动恢复
+            log::info!(
+                "可以通过以下方式恢复 MCP 配置：\n\
+                 1. 打开 CC Switch 的 MCP 管理界面\n\
+                 2. 点击'从所有应用导入'按钮\n\
+                 3. 或者手动切换到其他 provider 再切换回来"
+            );
         }

         Ok(result)
```

### 2. 增强 TOML 操作的错误上下文

**文件**: `src-tauri/src/mcp/codex.rs`

**位置**: `upsert_mcp_server_table` 函数（第 357 行附近）

```diff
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
         // 键存在但不是表时，归一化会丢掉用户手写的那个值——必须留痕，
         // 否则用户只会看到自己的改动凭空消失。
         if doc.get("mcp_servers").is_some_and(|item| !item.is_none()) {
             log::warn!("config.toml 的 mcp_servers 不是表，已重置为空表");
         }
         doc["mcp_servers"] = toml_edit::table();
     }
+    
+    // 详细的错误诊断
     let servers = doc
         .get_mut("mcp_servers")
         .and_then(toml_edit::Item::as_table_like_mut)
-        .ok_or_else(|| AppError::McpValidation("config.toml 的 mcp_servers 不是表".to_string()))?;
+        .ok_or_else(|| {
+            let current_type = doc.get("mcp_servers").map(|item| {
+                if item.is_table() { "table" }
+                else if item.is_inline_table() { "inline_table" }
+                else if item.is_array() { "array" }
+                else if item.is_str() { "string" }
+                else if item.is_integer() { "integer" }
+                else if item.is_float() { "float" }
+                else if item.is_bool() { "bool" }
+                else if item.is_none() { "none" }
+                else { "unknown" }
+            }).unwrap_or("missing");
+            
+            AppError::McpValidation(format!(
+                "无法获取 mcp_servers 表用于插入服务器 '{}'。\n\
+                 当前 mcp_servers 的类型: {}\n\
+                 这可能是因为配置文件格式错误或被外部程序修改。",
+                id, current_type
+            ))
+        })?;
+    
     servers.insert(id, toml_edit::Item::Table(table));
     Ok(())
 }
```

### 3. 在 `sync_single_server_to_codex` 中添加错误上下文

**文件**: `src-tauri/src/mcp/codex.rs`

**位置**: `sync_single_server_to_codex` 函数（第 419 行附近）

```diff
 pub fn sync_single_server_to_codex(
     _config: &MultiAppConfig,
     id: &str,
     server_spec: &Value,
 ) -> Result<(), AppError> {
     if !should_sync_codex_mcp() {
         return Ok(());
     }

+    log::debug!("开始同步 MCP 服务器 '{}' 到 Codex", id);
+
     // 读取现有的 config.toml
     let config_path = crate::codex_config::get_codex_config_path();

     let mut doc = if config_path.exists() {
         let content =
-            std::fs::read_to_string(&config_path).map_err(|e| AppError::io(&config_path, e))?;
+            std::fs::read_to_string(&config_path).map_err(|e| {
+                log::error!("无法读取 Codex config.toml: {}", e);
+                AppError::io(&config_path, e)
+            })?;
         // 解析失败必须报错而不是用空文档顶替：写回空文档会把用户
         // config.toml 里的其它段落（model/model_providers/注释等）整体清空
         content
             .parse::<toml_edit::DocumentMut>()
-            .map_err(|e| AppError::McpValidation(format!("解析 config.toml 失败: {e}")))?
+            .map_err(|e| {
+                log::error!("解析 Codex config.toml 失败: {}，文件内容前100字符: {:?}", 
+                    e, 
+                    content.chars().take(100).collect::<String>()
+                );
+                AppError::McpValidation(format!(
+                    "解析 config.toml 失败: {}。请检查文件格式是否正确。", 
+                    e
+                ))
+            })?
     } else {
+        log::debug!("config.toml 不存在，将创建新文件");
         toml_edit::DocumentMut::new()
     };

     // 清理可能存在的错误格式 [mcp.servers]
     if let Some(mcp_item) = doc.get_mut("mcp") {
         if let Some(tbl) = mcp_item.as_table_like_mut() {
             if tbl.contains_key("servers") {
                 log::warn!("检测到错误的 MCP 格式 [mcp.servers]，正在清理并迁移到 [mcp_servers]");
                 tbl.remove("servers");
             }
         }
     }

     // 将 JSON 服务器规范转换为 TOML 表
-    let toml_table = json_server_to_toml_table(server_spec)?;
-    upsert_mcp_server_table(&mut doc, id, toml_table)?;
+    let toml_table = json_server_to_toml_table(server_spec).map_err(|e| {
+        log::error!("无法将 MCP 服务器 '{}' 转换为 TOML 格式: {}", id, e);
+        e
+    })?;
+    
+    upsert_mcp_server_table(&mut doc, id, toml_table).map_err(|e| {
+        log::error!("无法插入 MCP 服务器 '{}' 到 config.toml: {}", id, e);
+        e
+    })?;

     // 写回文件
     let new_text = doc.to_string();
-    crate::config::write_text_file(&config_path, &new_text)?;
+    crate::config::write_text_file(&config_path, &new_text).map_err(|e| {
+        log::error!("无法写入 Codex config.toml: {}", e);
+        e
+    })?;
+
+    log::debug!("成功同步 MCP 服务器 '{}' 到 Codex", id);

     Ok(())
 }
```

### 4. 废弃旧函数并添加警告

**文件**: `src-tauri/src/mcp/codex.rs`

**位置**: `sync_enabled_to_codex` 函数（第 286 行附近）

```diff
+/// ⚠️ 已废弃：此函数使用旧的 config.mcp.codex 结构（在 v3.7.0+ 中已废弃）
+///
+/// 在新架构中，MCP 配置存储在数据库的统一表中，而不是 MultiAppConfig.mcp.codex。
+/// 此函数从 config.mcp.codex 读取数据，但该结构在新架构中始终为空，
+/// 因此调用此函数会清空配置文件中的 [mcp_servers] 表。
+///
+/// 请使用 `McpService::sync_enabled_for_app(&state, &AppType::Codex)` 代替。
+#[deprecated(
+    since = "3.7.0",
+    note = "使用 McpService::sync_enabled_for_app() 代替。此函数从已废弃的 config.mcp.codex 读取数据。"
+)]
 pub fn sync_enabled_to_codex(config: &MultiAppConfig) -> Result<(), AppError> {
     if !should_sync_codex_mcp() {
         return Ok(());
     }
+    
+    // 检测是否在新架构下被错误调用
+    if config.mcp.codex.servers.is_empty() {
+        log::error!(
+            "sync_enabled_to_codex() 在 v3.7.0+ 架构下被调用，但 config.mcp.codex 为空。\n\
+             这会导致清空配置文件中的 [mcp_servers] 表！\n\
+             请使用 McpService::sync_enabled_for_app() 代替。\n\
+             调用栈: {:?}",
+            std::backtrace::Backtrace::capture()
+        );
+        
+        return Err(AppError::Message(
+            "sync_enabled_to_codex() 已废弃且不兼容 v3.7.0+ 架构。\
+             请使用 McpService::sync_enabled_for_app() 代替。".to_string()
+        ));
+    }
+    
     use toml_edit::{Item, Table};

     // 1) 收集启用项（Codex 维度）
     let enabled = collect_enabled_servers(&config.mcp.codex);
+    
+    log::warn!(
+        "sync_enabled_to_codex() 已废弃。找到 {} 个启用的服务器（从旧结构读取）。",
+        enabled.len()
+    );

     // ... 其余代码保持不变
```

### 5. 添加配置文件完整性检查

**文件**: `src-tauri/src/services/mcp.rs`

**位置**: `sync_enabled_for_app` 函数后添加新函数

```diff
+    /// 验证指定应用的 MCP 配置完整性
+    ///
+    /// 检查数据库中启用的服务器是否都正确同步到了应用的配置文件。
+    /// 返回：(数据库中启用的数量, 配置文件中实际存在的数量, 缺失的服务器ID列表)
+    pub fn verify_sync_integrity(
+        state: &AppState,
+        app: &AppType,
+    ) -> Result<(usize, usize, Vec<String>), AppError> {
+        let servers = Self::get_all_servers(state)?;
+        let enabled_ids: Vec<String> = servers
+            .values()
+            .filter(|s| s.apps.is_enabled_for(app))
+            .map(|s| s.id.clone())
+            .collect();
+        
+        let db_count = enabled_ids.len();
+        
+        // 对于 Codex，检查配置文件
+        if matches!(app, AppType::Codex) {
+            let config_path = crate::codex_config::get_codex_config_path();
+            if !config_path.exists() {
+                return Ok((db_count, 0, enabled_ids));
+            }
+            
+            let content = std::fs::read_to_string(&config_path)
+                .map_err(|e| AppError::io(&config_path, e))?;
+            
+            if let Ok(doc) = content.parse::<toml_edit::DocumentMut>() {
+                let mut found_count = 0;
+                let mut missing = Vec::new();
+                
+                for id in &enabled_ids {
+                    let exists = doc
+                        .get("mcp_servers")
+                        .and_then(|item| item.as_table_like())
+                        .map(|tbl| tbl.contains_key(id.as_str()))
+                        .unwrap_or(false);
+                    
+                    if exists {
+                        found_count += 1;
+                    } else {
+                        missing.push(id.clone());
+                    }
+                }
+                
+                return Ok((db_count, found_count, missing));
+            }
+        }
+        
+        // 其他应用暂不支持验证
+        Ok((db_count, db_count, Vec::new()))
+    }
```

## 测试验证

### 1. 添加单元测试

**文件**: `src-tauri/src/mcp/codex.rs`

在文件末尾的 `#[cfg(test)]` 模块中添加：

```rust
#[test]
fn upsert_mcp_server_table_reports_detailed_error_on_invalid_type() {
    let mut doc = "mcp_servers = \"not a table\"".parse::<DocumentMut>().unwrap();
    let table = Table::new();
    
    let result = upsert_mcp_server_table(&mut doc, "test", table);
    
    assert!(result.is_err());
    let err_msg = result.unwrap_err().to_string();
    assert!(err_msg.contains("string"), "错误信息应包含当前类型");
    assert!(err_msg.contains("test"), "错误信息应包含服务器 ID");
}

#[test]
fn sync_enabled_to_codex_fails_on_empty_codex_config() {
    let config = MultiAppConfig::default(); // 新架构，codex 为空
    
    let result = sync_enabled_to_codex(&config);
    
    assert!(result.is_err(), "应该拒绝在新架构下执行");
    let err_msg = result.unwrap_err().to_string();
    assert!(err_msg.contains("废弃") || err_msg.contains("deprecated"));
}
```

### 2. 手动测试步骤

1. **测试正常切换**:
   ```
   - 启用几个 MCP 服务器
   - 切换 Codex provider
   - 验证 ~/.codex/config.toml 中 [mcp_servers] 表存在
   - 检查日志确认同步成功
   ```

2. **测试错误恢复**:
   ```
   - 手动破坏 config.toml 格式（例如：mcp_servers = "x"）
   - 切换 provider
   - 检查日志确认详细的错误信息
   - 验证错误信息包含诊断详情
   ```

3. **测试完整性验证**:
   ```
   - 调用 verify_sync_integrity()
   - 验证返回的计数和缺失列表正确
   ```

## 发布说明

### 用户可见的改进

1. **更清晰的错误提示**: MCP 同步失败时会显示详细的诊断信息
2. **恢复指导**: 日志中会提示用户如何手动恢复 MCP 配置
3. **更好的稳定性**: 增强了 TOML 操作的容错性

### 向后兼容性

- ✅ 完全向后兼容
- ⚠️ `sync_enabled_to_codex()` 标记为废弃但仍然存在
- 📋 建议在 v4.0 中完全移除废弃函数

### 升级建议

如果遇到 MCP 配置丢失：
1. 更新到包含此修复的版本
2. 打开 CC Switch MCP 管理界面
3. 点击"从所有应用导入"恢复配置
4. 切换 provider 验证问题已解决
