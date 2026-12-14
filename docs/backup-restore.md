# 备份与恢复

单用户场景下，只需要保护两样东西：

- **PDF 目录**：最终笔迹的物化结果，任何阅读器都能打开；
- **`data/`**：SQLite 索引、CRDT snapshot、bake 事务与锁。

## 备份前

不要直接复制正在烘焙的 PDF/SQLite。二选一：

```bash
# A. 停服务端
docker compose stop inklayer
# 或 Ctrl+C / 停止源码进程

# B. 不停服务，先对活动文档 flush（仍建议避免同时写入）
curl -X POST -H "Authorization: Bearer $INKLAYER_TOKEN" \
  "http://127.0.0.1:7801/api/v1/docs/<doc_id>/flush?wait=1"
```

## 创建备份

```bash
node scripts/backup.mjs \
  --vault ./vault \
  --data ./data \
  --out ./backups
```

输出：

```text
backups/vessel-pdf-2026-12-14T07-06-38/
├── vault/...
├── data/...
└── manifest.json
```

`manifest.json` 记录每个文件的 SHA-256。可用以下命令校验：

```bash
node scripts/backup-verify.mjs ./backups/vessel-pdf-2026-12-14T07-06-38
```

## 恢复

先停服务端，再恢复到一个**空目录**验证：

```bash
docker compose stop inklayer
node scripts/backup-verify.mjs <backup-dir>

# 先恢复到临时目录，确认 PDF 能打开、文档数量正确
mkdir -p restore-test
cp -a <backup-dir>/vault restore-test/vault
cp -a <backup-dir>/data restore-test/data
```

确认无误后，再覆盖正式目录：

```bash
mv vault vault.old
mv data data.old
cp -a <backup-dir>/vault ./vault
cp -a <backup-dir>/data ./data
docker compose up -d
```

`vault.old` / `data.old` 至少保留到确认新数据可用。

## 只恢复 PDF

如果只保留 `vault/`，PDF 中的 `/Polygon`、`/FreeText` 注释仍在，其他阅读器可以查看；
但服务端会缺少 CRDT snapshot，无法完整恢复 tombstone、作者、创建时间等编辑层信息。
不要在没有 snapshot 的情况下让服务端用空 CRDT 重新烘焙已有注释文档。

## 建议

- 每次升级/大改前备份；
- 定期把备份复制到另一块磁盘/NAS；
- 定期做一次“恢复到临时目录”演练；
- 不要在备份目录里保留明文 token。
