# NetBackup for Oracle restore and recovery

Version 2.4.3 · Linux · Bash · Oracle RMAN over NetBackup SBT

`nbu_oracle_auto_restore2.4.3.sh` restores an Oracle primary control file and the whole database from NetBackup, applies redo, and leaves the target instance **MOUNTED** for DBA review. The target Oracle home, instance parameters, storage and NetBackup client must be prepared before running the script.

**Impact.** After a 30-second abort window, the script runs `STARTUP FORCE NOMOUNT` on the specified target SID and restores the control file to the configured destination. An incorrect SID or file destination can interrupt or overwrite an existing database.

## Choose the recovery mode

| Scenario | Invocation | Conditions |
|---|---|---|
| Restore to original filesystem locations | Leave `datafile_path` unset | Paths recorded in the restored control file must be valid on the target host. |
| Restore to a different filesystem directory | Set `datafile_path` to an existing writable absolute directory | A mounted shared filesystem can be used. Verify control file, archive and FRA destinations separately. |
| Restore to original ASM locations | Leave `datafile_path` unset | The source must already use ASM. Verify the full ASM file names and target disk groups, and ensure the target has exclusive use of the restore destinations. A matching disk group name alone is insufficient. |
| Restore into a different ASM location or migrate filesystem files to ASM | Use a separate ASM-aware RMAN procedure | The script checks `datafile_path` as a Linux directory and builds filesystem-style names. A value such as `+DATA` fails that check. |
| Restore a single-instance backup on a RAC node | Use one target instance for the restore, with cluster mode disabled for that instance | Prepare isolated destinations and keep other instances of the target database stopped. After recovery and opening, use the Oracle procedure for converting to RAC. |

For **single instance on ASM → RAC on ASM**, the original-path branch can perform the restore stage if the recorded ASM paths are valid for the target. Set the target startup parameters to use the intended ASM control file locations and, where applicable, `CLUSTER_DATABASE=FALSE` during the single-instance restore. Review online redo and tempfile paths before opening. RAC conversion is a separate stage covering shared storage, redo threads, per-instance undo, cluster parameters and Clusterware registration. [Oracle RAC conversion guide](https://docs.oracle.com/en/database/oracle/oracle-database/19/racad/converting-single-instance-oracle-databases-to-oracle-rac-and-oracle-rac-one-node.html)

## Prerequisites

- **NetBackup.** Install and configure the NetBackup client and Oracle integration on the recovery host. The script uses `/usr/openv/netbackup/bin/bplist` and explicitly loads `/usr/openv/netbackup/bin/libobk.so64` in RMAN. For an alternate-client restore, the destination client must be authorised to browse and restore the source client's images. Verify actual SBT access to the required control file, datafile and archived redo backup pieces. [NetBackup alternate-client restore](https://www.veritas.com/support/en_US/doc/150074749-162660077-0/v15496823-162660077)
- **Compatibility.** Check the exact Oracle release, Linux distribution and version, CPU architecture and NetBackup client release against the vendor matrices. The script header describes an intended Oracle 12c–23ai and NetBackup 10.x/11.x scope. [NetBackup 10.x agent compatibility](https://www.veritas.com/support/en_US/doc/NB_10_DBSCL) · [NetBackup 11.x agent compatibility](https://origin-download.veritas.com/resources/content/live/OSVC/100046000/100046445/en_US/nbu_110_db_scl.html)
- **Linux.** Run on the target Oracle host with Bash, standard Linux utilities, and the intended Oracle home's `rman` and `sqlplus` on `PATH`. The script checks membership in `oinstall`. The account also needs local OS authentication for `SYSDBA`, write access to the restore destinations and space in the log and temporary directories. The script sets `en_US.UTF-8` for command output parsing.
- **Oracle.** Prepare the target PFILE or SPFILE and verify the source database identity, target SID, `DB_NAME`, `CONTROL_FILES`, archive destinations and FRA. For ASM, verify disk group access from the target instance. For encrypted backups or datafiles, prepare the required Oracle keystore or decryption credentials before restore. [Oracle RMAN RESTORE reference](https://docs.oracle.com/en/database/oracle/oracle-database/19/rcmrf/RESTORE.html)

## Run the script

Run these commands from the directory containing the script. Bash can be invoked directly. The `sh` entry point also hands execution to Bash.

```bash
bash ./nbu_oracle_auto_restore2.4.3.sh --help

# Latest recovery, original paths. This also applies to eligible ASM restores.
bash ./nbu_oracle_auto_restore2.4.3.sh -sourceclient prod-db01 -sid RESTORE1

# Point-in-time recovery using an explicit target PFILE
ora_pfile=/u01/restore/initRESTORE1.ora \
  bash ./nbu_oracle_auto_restore2.4.3.sh \
  -sourceclient prod-db01 -sid RESTORE1 -policy ORACLE_PROD \
  -recovertime "11/30/2026 13:40:50"

# Redirect to an existing filesystem directory
datafile_path=/restore/RESTORE1 ora_pfile=/u01/restore/initRESTORE1.ora \
  bash ./nbu_oracle_auto_restore2.4.3.sh \
  -sourceclient prod-db01 -sid RESTORE1
```

| Input | Meaning |
|---|---|
| `-sourceclient` | Required. NetBackup client name under which the Oracle backups were written. The script also passes it to RMAN as `NB_ORA_CLIENT`. |
| `-sid` | Required. Local target Oracle SID. The script exports it as `ORACLE_SID`. |
| `-policy` | Optional. Filters the NetBackup control file listing. RMAN chooses datafile and redo backups from the restored repository and allocated channels. |
| `-recovertime` | Optional. Point-in-time recovery target in `MM/DD/YYYY HH24:MI:SS`. Confirm that the requested wall-clock time matches the Oracle recovery time convention and the timestamps used in the NetBackup listing. The input carries no timezone offset. |
| `ora_pfile` | Optional. Existing target PFILE used for `STARTUP FORCE NOMOUNT`. If omitted, Oracle uses its usual parameter-file search. |
| `datafile_path` | Optional. An existing directory for filesystem redirection. To use original paths, ensure this variable is unset or empty in the calling environment. |

## How the recovery point is selected

1. The script lists Oracle control file backup pieces with `bplist -t 4` and the pattern `'/c*trl*'`. Discovery depends on the backup piece naming convention, the configured NetBackup server and the default listing date range. The script does not pass a start date.
2. For an explicit time, the script requires the target to fall within the oldest and newest listed control file backup timestamps. It starts with the earliest control file at or after the target. If archived redo metadata looks insufficient, it tries newer control files. This date gate can reject targets that a separate RMAN procedure might recover.
3. Without an explicit time, the script starts with the newest control file. If it can estimate a target, it prompts the operator to accept it. Declining the target, responding with anything other than yes, or reaching end of input runs recovery without `SET UNTIL TIME`. In that mode Oracle may request additional archived redo or online redo, and the script cannot report an exact recovery timestamp.
4. The estimate uses the latest archived redo `Next Time` in available SBT backup sets for each thread present in the parsed output, then takes the earliest of those times. It does not establish sequence continuity, identify missing threads, or verify media readability. Actual recoverability is established by RMAN recovery. [Oracle RMAN advanced recovery](https://docs.oracle.com/en/database/oracle/oracle-database/19/bradv/rman-recovery-advanced.html)

## During and after recovery

- RMAN uses the mounted control file repository with `NOCATALOG`. Defaults are four SBT channels for restoring datafiles and two for recovery. The script reports a backup-read estimate where available. Time estimation is disabled by default.
- In filesystem redirection, the script switches datafile names, updates tempfile references and renames online redo members. It issues `CLEAR LOGFILE` on the online redo groups before media recovery. Review all target names and preserve any redo required for the recovery before choosing this mode. The script checks for redo members that map to the same destination name.
- The session log is written to `$HOME/hoyeung_nbora_log/<user>-<timestamp>.log`. Use the log to identify the selected control file, recovery target, RMAN output and first failing stage. A failed run can leave the instance in `NOMOUNT` or `MOUNTED`, with file changes already applied. Check the actual state and paths before retrying.
- On success, review RMAN output and verify the target identity and file locations. Inspect `V$DATAFILE`, `V$TEMPFILE`, `V$LOGFILE` and `V$CONTROLFILE` as appropriate. When ready to open the recovered database from the backup control file, run `ALTER DATABASE OPEN RESETLOGS;` as SYSDBA. Verify database and application state afterwards and take a fresh backup under the intended policy. [Oracle RMAN RECOVER reference](https://docs.oracle.com/en/database/oracle/oracle-database/19/rcmrf/RECOVER.html)

## Where to look when a run stops

| Symptom | First checks |
|---|---|
| No control file pieces found | Source client name, alternate-client authorisation, policy filter, backup piece naming and listing date range. |
| Control file restore or SBT allocation fails | Effective Oracle home, SBT library path, client configuration, source backup access and NetBackup job diagnostics. |
| PITR rejected or RMAN requests another log | Listed control file window, correct incarnation, required sequences per thread, and whether the required backups are readable. |
| Restore or open fails on a file path | Target PFILE/SPFILE and mounted file names. For ASM, check the full names, disk group access and whether the intended destination is already in use. |
