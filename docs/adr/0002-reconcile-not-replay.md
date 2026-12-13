# ADR-0002：Baker 采用 Reconcile（对账）而非事件回放

- **状态**：Accepted
- **日期**：2026-12-11
- **上下文**：服务端需要把 CRDT 中的笔迹写进 PDF。可选方案：
  1. 记录每次 CRDT 事务的事件日志，按日志逐条应用（add/delete）；
  2. 每次烘焙做集合对账：`Desired`（CRDT 活笔画） ⇄ `Present`（PDF 中 `/NM=inklayer_v1_*` 注释） ⇄ `Ledger`（SQLite 账本）。

## 决策

采用 2。每轮烘焙：

```
to_add    = Desired − Present
to_remove = Present − Desired
to_update = Present ∩ Desired 且 bbox/page 变化
```

写入完成后更新 Ledger；任何不一致都可在下一轮自愈。

## 理由

- **事件会丢**：进程崩溃、Watcher 丢事件、外部工具改写文件都会让回放状态与磁盘脱节；对账不依赖历史，只依赖当前真相。
- **外部覆盖自愈**：Acrobat 全量保存清空 `/Annots` 后，对账看到 `Desired − Present = 全部笔画`，自动补写（F02）。
- **幂等**：同一轮重复执行无副作用；测试只需断言集合关系，不需要模拟事件序列。
- **可恢复**：启动时从 PDF 扫描 `/NM` 重建 `Present`，即使 SQLite 账本丢失也能安全重建。

## 后果

- ✅ 去掉一整类"日志 vs 磁盘"不一致缺陷。
- ✅ 外部变更的恢复路径与正常写入路径是同一条代码路径，测试覆盖率高。
- ⚠️ 每次烘焙需要枚举目标页的 `/Annots`（O(annotations)），对大页数文档用内存索引 + 脏页过滤控制成本。
- ⚠️ 必须在烘焙期间持锁并校验文件签名，否则对账基线会被并发改写。
