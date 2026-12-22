# SQL Server backup inventory

As of 2026-12-19, read from each server's msdb history, its backup folders, and the Azure Backup vaults. All times are UTC (every SQL server's clock is UTC).

Every SQL server has up to three layers:

1. **Native backups** — SQL Agent jobs write compressed `.bak` full backups to a local disk folder. No log or differential backups.
2. **Azure Backup** — the `sql-daily-full` policy in a Recovery Services vault (`sql-daily-full-express` for SQL Express). Applies to 13 servers.
3. **Blob copy for the Grok bot** — the newest native QCIDB `.bak` from 11 servers is copied to `https://qcisqlbakfiles.blob.core.windows.net/qcidb/<server>/<file>`.
4. **Private blob copy** — QCIFinSQL, QCILegalSQL and DevSQLServer send their newest QCIDB (DevSQLServer: QCIDB-Develop) `.bak` to `qcifinlegalbak/sqlbak` (section 4). The Grok bot has no access to it.

## 1. Native backups

Retention is how many backups the folder keeps.

| Server | Database | Daily start | Takes | Folder | Retention | File name |
|---|---|---|---|---|---|---|
| apisql | QCIDB | 08:00 | ~5 min | `B:\MSSQL\Backup\QCIDB` | 7 days | `QCIDB_backup_YYYY_MM_DD_HHMMSS_NNNNNNN.bak` |
| apisql | QCIGEO | 08:04 | ~50 min | `B:\MSSQL\Backup\QCIGEO` | 3 files | `QCIGEO_backup_…` (same pattern) |
| grqcisql01 | QCIDB | 01:00 | ~20 min | `K:\MSSQL\Backup\QCIDB` | newest 5 | `QCIDB_YYYYMMDD_HHMMSS.bak` |
| grqcisql01 | QCIDB_BETGRW | 01:30 | ~45 min | `K:\MSSQL\Backup\QCIDB_BETGRW` | newest 5 | `QCIDB_BETGRW_YYYYMMDD_HHMMSS.bak` |
| lammessqlserver | qcidb | 01:30 | <1 min | `K:\MSSQL\Backup\QCIDB` | newest 5 | `qcidb_YYYYMMDD_HHMMSS.bak` |
| lammesplayersql | QCIDBDMZ, lammes, lammesdev | 01:30, 01:35, 01:40 | — | `K:\MSSQL\Backup\<DB>` | newest 5 | `<DB>_YYYYMMDD_HHMMSS.bak`. Jobs installed 2026-12-21; first good run 2026-12-22 |
| neosqlserver | QCIDB | 08:00 | ~40 min | `K:\MSSQL\Backup\QCIDB` | 7 days | `QCIDB_FULL_YYYYMMDD_HHMMSS.bak` |
| newdevelop2sql | QCIDB | 08:00 | ~30 min | `K:\MSSQL\Backup\QCIDB` | 7 days | `QCIDB_FULL_YYYYMMDD_HHMMSS.bak` |
| newdevelopsql | QCIDB | 08:00 | ~50 min | `K:\MSSQL\Backup\QCIDB` | 7 days | `QCIDB_FULL_YYYYMMDD_HHMMSS.bak` |
| qcidemosql | QCIDB | 08:00 | ~15 min | `K:\MSSQL\Backup\QCIDB` | 7 days | `QCIDB_FULL_YYYYMMDD_HHMMSS.bak` |
| qcihotfixsql | QCIDB | 08:00 | ~35 min | `K:\MSSQL\Backup\QCIDB` | 7 days | `QCIDB_FULL_YYYYMMDD_HHMMSS.bak` |
| qcireplitsql | qcidb | 09:05 | ~2 h | `F:\MSSQL\Backup\qcidb` | **newest 1 only** | `qcidb_FULL_YYYYMMDD_HHMMSS.bak` (ran 6 of the last 8 days) |
| rsgsqlserver | QCIDB | 08:00 | ~30 min | `F:\MSSQL\Backup\QCIDB` | 7 days | `QCIDB_FULL_YYYYMMDD_HHMMSS.bak` |
| stockyardsdbserver | QCIDB | 00:01 | ~2 min | `G:\MSSQL\Backup\QCIDB` | 7 days | `QCIDB_backup_YYYY_MM_DD_HHMMSS_NNNNNNN.bak` |
| stockyardsdbserver | QCIDBDMZ | 00:03 | ~1 min | `G:\MSSQL\Backup\QCIDBDMZ` | 7 days | same pattern |
| stockyardsdbserver | STKYRD_TRANS | 00:04 | <1 min | `G:\MSSQL\Backup\STKYRD_TRANS` | 7 days | same pattern |
| stockyardsdbserver | STOCKLAKE | 00:04 | ~1 min | `G:\MSSQL\Backup\STOCKLAKE` | 7 days | same pattern |
| stockyardsappserver | QCIDBDMZ (Express) | 01:30 | <1 min | `F:\MSSQL\Backup\QCIDBDMZ` | newest 5 | `QCIDBDMZ_YYYYMMDD_HHMMSS.bak`, uncompressed (about 8 MB). Scheduled task `QCI - Backup QCIDBDMZ` (Express has no SQL Agent); first good run 2026-12-21 |
| devsqlserver | QCIDB-Develop | 08:00 | ~1 h 40 min | `K:\MSSQL\Backup\QCIDB-Develop` | 7 days | — |
| qcifinsql | QCIDB | 02:00 | <1 min | `F:\MSSQL\Backup` | 7 days | — |
| qcilegalsql | QCIDB | 09:00 | ~35 min | `K:\MSSQL\Backup\QCIDB` | newest 5 | `QCIDB_YYYYMMDD_HHMMSS.bak`, **encrypted** (AES-256, certificate `QCI_BackupCert`) |
| qcilegalsql | QCIDB weekly | Sun 11:00 | — | `K:\MSSQL\QCIDB_weekly\<yyyymmdd>\` | latest set | 64-file striped set, **encrypted** with the same certificate |

How these were checked:

- **Retention** comes from the files on disk today.
- **"7 days"** means the job deletes `.bak` files older than 7 days, so about 8 files are on disk.
- **File-name patterns** for devsqlserver and qcifinsql weren't checked.
- **QCILegalSQL's QCIDB uses TDE.** Restoring its backups needs the certificate.

## 2. Azure Backup (`sql-daily-full`)

The policy is the same in all 3 vaults:

- **Full backup:** daily at 12:00. On grqcisql01 it runs at 05:00. Compressed.
- **Log backup:** every hour, for databases in FULL recovery.
- **Retention:**
  - 7 daily fulls.
  - 1 weekly (Sunday).
  - 1 monthly (first Sunday).
  - Logs kept 7 days.
- **Storage:** locally redundant.
- **Auto-protection:** on for every instance, so new databases are added automatically. System databases are included.
- **First runs:** 2026-12-19, all 83 databases Healthy.
- **SQL Express (stockyardsappserver):** Express can't compress backups, so it uses `sql-daily-full-express` in `qci-backup-westus3-lrs`. That policy is a copy of `sql-daily-full` with compression off. Added 2026-12-21 with an on-demand full of each database (kept to 2027-02-04, since on-demand fulls must be kept at least 45 days). 87 databases in total.

| Vault (resource group `rg-qci-backups`) | Server | Databases protected |
|---|---|---|
| `qci-backup-westus2-lrs` | apisql | QCIDB, QCIGEO, QCITEST, QCIInfrastructure |
| | neosqlserver | QCIDB |
| | newdevelopsql | QCIDB, QCIDB-INSTALL01*, QCI-Analysis(Matt)*, QCIDB_Mktg, QCIDB_Andrew, QCIDB_APIDevelop, QCIDB_GEO, QCIDB-Ralph, QCIDB_FixedSource, Reference_Multi_TechViz_28, QCIDB_Test |
| | qcidemosql | QCIDB, QCIDB_FixedSource |
| | qcihotfixsql | QCIDB, QCIDB_FixedSource, QCIDB_Test |
| | qcireplitsql | QCIDB, QCIDBR*, OpenGS*, QCIDB_FixedSource, QCIDB-INSTALL01*, QCIF_QCI*, Winoasis*, QCIDB_PreDevelop_20261204, QCIDB_PreAlign_20261206 |
| | rsgsqlserver | QCIDB |
| `qci-backup-westus3-lrs` | lammesplayersql | QCIDBDMZ*, lammes*, lammesdev* |
| | lammessqlserver | qcidb |
| | newdevelop2sql | QCIDB, QCIDB_FixedSource, QCIDB-INSTALL01 |
| | stockyardsdbserver | QCIDB, QCIDBDMZ, STKYRD_TRANS*, STOCKLAKE |
| | stockyardsappserver (Express) | QCIDBDMZ, plus master, model, msdb |
| `qci-backup-canadacentral-lrs` | grqcisql01 | QCIDB, QCIDB_BETGRW, DWConfiguration*, DWDiagnostics, DWQueue |

\* FULL recovery, so these also get hourly log backups. Databases not listed in section 1 have Azure Backup only.

You can't download Azure Backup recovery points as files directly. To get one:

- restore it to a SQL instance, or
- use "Restore as files" to write `.bak` files to a folder on a VM that is registered in the same vault.

The Grok service principal has Backup Reader on `rg-qci-backups`. It can see items, jobs and alerts, but can't restore.

## 3. Blob copy for the Grok bot

- **Source:** the newest native QCIDB full of each server.
- **Schedule:** an hourly scheduled task, `QCI - Upload QCIDB backup to blob`, which uses AzCopy with the VM's managed identity. A backup reaches blob within about an hour of finishing, plus upload time.
- **Servers (11):** apisql, grqcisql01, lammessqlserver, neosqlserver, newdevelop2sql, newdevelopsql, qcidemosql, qcihotfixsql, qcireplitsql, rsgsqlserver, stockyardsdbserver.
  - Blob folder = the Windows computer name, lower-cased. stockyardsdbserver's folder is `stockyardsdbser`.
  - The blob name is the native file name from section 1.
- **When files arrive** (2026-12-19):
  - stockyardsdbser ~01:00
  - lammessqlserver ~02:00
  - grqcisql01 ~02:15
  - apisql ~09:00
  - the rest 09:10–09:25
  - qcireplitsql ~11:35, the last one

  Read after 12:30.
- **Retention:** a lifecycle rule deletes blobs about 2 days after upload. Read daily.
- **Access:** service principal `grok-qcidb-backup-reader` (appId `a2cbac61-4e5d-44be-ae60-2975469e4693`, tenant `22f93914-2800-4e30-96df-a85b20c8cc9c`). It has Storage Blob Data Reader on the `qcidb` container only. It can list and read, but not write or delete. Since 2026-12-21 it also has Backup Reader on resource group `rg-qci-backups`, so it can read the vaults' items, jobs, policies and alerts (section 2). It can't back up, restore or change anything.
- **Daily volume:** about 660 GB.
- **Not copied:**
  - databases other than QCIDB;
  - lammesplayersql, which has no QCIDB;
  - devsqlserver, qcifinsql and qcilegalsql;
  - Azure Backup recovery points.

## 4. Private blob copy (QCIFinSQL, QCILegalSQL, DevSQLServer)

- **Storage:** account `qcifinlegalbak` (resource group `rg-qci-private-backups`, QCI Internal, westus2, LRS), container `sqlbak`. Files are at `<server>/<native file name>`.
- **Locked down:** shared-key access is off, so there are no account keys or SAS tokens. Public access is off, and TLS 1.2 is the minimum.
- **Who can read:** only Babu's account, through Storage Blob Data Contributor on the account.
- **Who can write:** each server signs in as its own service principal in the QCI Internal tenant: `qci-qcifinsql-bak-uploader`, `qci-qcilegalsql-bak-uploader` and `qci-devsqlserver-bak-uploader` (added 2026-12-21).
  - All three have the write-only role `QCI Backup Blob Uploader` on the container; they can't read, list or delete.
  - The VMs' own managed identities can't be used, because they belong to the Pay-As-You-Go tenant.
  - Each secret is DPAPI-encrypted to the machine in `C:\ProgramData\QCI\BlobUpload\spn-private.json`, readable only by SYSTEM and Administrators. The secrets expire around 2027-12-19 (DevSQLServer's around 2027-12-21).
- **Schedule:** the hourly task `QCI - Upload QCIDB backup to private blob` sends the newest single-file native QCIDB full (on DevSQLServer, `QCIDB-Develop`, about 107 GB a day). The QCILegalSQL weekly 64-file striped set isn't sent.
- **What's sent:** QCILegalSQL's files stay encrypted with the `QCI_BackupCert` certificate, which is not stored here. Without that certificate and its private key they can't be restored. `sql/export-certificates.sql` exports it; as of 2026-12-22 no copy exists outside the server.
- **Retention:** a lifecycle rule deletes files about 7 days after upload.
- **Limit:** QCI Internal subscription Owners can still grant themselves access, because Azure permissions can't stop that. Assignments are visible in the account's Access control (IAM).

## Not backed up / other

- **devsqlserver, qcifinsql, qcilegalsql:** native backups, plus the private blob copy (section 4).
- **devsqlserver, qcifinsql, qcilegalsql** have no Azure Backup. They're in the QCI Pay-As-You-Go subscription (tenant `bbc0108d-…`), where `Microsoft.RecoveryServices` isn't registered. Registering it was refused on 2026-12-22 (AuthorizationFailed); it needs Contributor or Owner on the whole subscription. Until then the private blob copy is their Azure backup.
- **No user databases:** grqciapp01, lammesappserver, neoappserver, newdevelopapp, qcidemoapp, qcidevappserver, qcifinapp, qcihotfixapp, qciplayer and rsgappserver run SQL Express with system databases only.
- **qci-portal-prod:** registered as a SQL VM, but no SQL instance is running.
- **Older vaults:**
  - `qci-backup-westus2`, `-westus3`, `-canadacentral` (geo-redundant) hold only soft-deleted entries, purged around 2026-12-31.
  - `defaultVault` (STOCKYARDS) and `NEODefaultVault` hold stale VM-backup entries. The last one completed on 2024-06-20.
