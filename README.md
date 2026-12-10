# Install-Striim.ps1 — Striim for Windows Setup & Maintenance Wizard

`Install-Striim.ps1` is a guided installer for **Striim 5.x+** on Windows. It installs, verifies, repairs, reconfigures, upgrades, and uninstalls the **Striim Forwarding Agent** (its primary use case) or a **Striim Node** — either the first server of a new cluster or a new server joining an existing one — handling every prerequisite — Java 17, the Visual C++ runtime, the Microsoft OLE DB driver, JDBC drivers, the Windows service, and keystore setup — in one pass.

You answer all questions up front, review a plan card showing exactly what will happen, approve **one** UAC elevation prompt, and the rest runs unattended. A full transcript is written for every run.

> **Striim 4.x?** This wizard supports Striim 5.x and later only (the Java 17 line). For 4.x installs, use the legacy `msjetchecker.ps1` instead.

---

## Contents

1. [Requirements](#requirements)
2. [Quick start](#quick-start)
3. [How an install works](#how-an-install-works)
4. [The interview, question by question](#the-interview-question-by-question)
    - [Metadata repository (Node)](#metadata-repository-node)
    - [Joining an existing cluster](#joining-an-existing-cluster)
5. [What gets installed](#what-gets-installed)
6. [Network requirements](#network-requirements)
7. [Command-line parameters](#command-line-parameters)
8. [Offline / air-gapped installs](#offline--air-gapped-installs)
9. [Maintenance menu (existing installs)](#maintenance-menu-existing-installs)
10. [Uninstalling](#uninstalling)
11. [Logs and transcripts](#logs-and-transcripts)
12. [Troubleshooting](#troubleshooting)
13. [Security notes](#security-notes)
14. [FAQ](#faq)

---

## Requirements

| Requirement | Detail |
|---|---|
| Operating system | 64-bit Windows (Windows Server 2016+ or Windows 10 1809+ recommended). 32-bit systems are rejected. |
| PowerShell | Windows PowerShell 5.1 (the Server 2016+ default) or PowerShell 7. No modules needed. |
| Account | Any user account to answer the interview. **One** UAC admin approval is required to execute the plan. |
| Disk | 500 MB minimum for an Agent; the install drive should never drop below 10% free. 15 GB free is recommended for a Node. |
| Memory | 256 MB – 1 GB for the agent itself, depending on the adapters in use. |
| CPU | Plan roughly one core per two MSJet instances. |
| Network | Outbound HTTPS to download Striim and prerequisites (or use [offline mode](#offline--air-gapped-installs)), plus [connectivity to your Striim cluster](#network-requirements). |

Every run opens with the wizard banner, including the installer's own version and a short SHA-256 of the script file that is actually running:

```
==========================================================================
            STRIIM  -  Install-Striim.ps1  Setup & Maintenance Wizard
            Installer v2026.12.09.3 (sha256 3f9a1c0b7e2d)
==========================================================================
```

The same line is written to every install transcript. If someone sends you a screenshot or a log, this tells you exactly which copy of the script they ran — a stale download (GitHub's raw URL can serve the previous file for a few minutes after a push) or a locally edited copy shows a different hash even when the version number matches.

For a fresh install, the interview then prints a system snapshot (OS, PowerShell version, cores, RAM) plus the requirement reference numbers, so you can sanity-check the machine before answering anything:

```
--- System snapshot ---
  OS:          Microsoft Windows Server 2019 Standard
  PowerShell:  5.1.17763.6414
  CPU cores:   8
  RAM:         16 GB

--- Striim agent requirements (for reference) ---
  Disk: 500 MB minimum; never let the drive drop below 10% free.
  RAM:  256 MB - 1 GB depending on adapters in use.
  CPU:  plan +1 core per 2 MSJet instances (N cores ~ 2N MSJet sources).
```

If the machine has less than 1 GB RAM you get a warning here but can continue.

---

## Quick start

From any PowerShell window (no admin needed yet):

```powershell
New-Item -ItemType Directory -Force C:\striim-installer | Out-Null
Set-Location C:\striim-installer
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Invoke-WebRequest -UseBasicParsing -Uri 'https://raw.githubusercontent.com/striim/windows-installer/main/Install-Striim.ps1' -OutFile 'Install-Striim.ps1'
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-Striim.ps1
```

- The working folder keeps the script and its `downloads\` cache out of `C:\Windows\System32`, which is where an elevated PowerShell window starts.
- The `Tls12` line and `-UseBasicParsing` make the download work on older Windows PowerShell 5.1 hosts and Server Core.
- Use straight quotes. Quotes copied from chat apps often turn curly, which other shells reject.

That's it. The wizard takes over:

- **Fresh machine** → interview → plan review → one UAC prompt → unattended install → verification report.
- **Machine with an existing Striim install** → [maintenance menu](#maintenance-menu-existing-installs) (verify / add drivers / update settings / manage service / reinstall / upgrade / uninstall / new install).

> **Tip:** run the script from the directory where you want the `downloads\` cache to live. Downloaded files are cached and reused on every subsequent run, so retries and reinstalls never re-download what's already present. If that directory isn't writable, the wizard uses `%LOCALAPPDATA%\Striim\installer\` instead and says so.

---

## How an install works

On a machine with no existing install, the wizard runs six phases:

```
Detect  →  Interview  →  Plan review  →  One UAC prompt  →  Execute  →  Verify
```

### 1. Detect

Looks for existing Striim installs three ways: registered Windows services (`Striim Agent` / `Striim`), well-known paths on every fixed drive (e.g. `C:\striim\Agent`), and a shallow one-level scan of each drive root for `*striim*` folders. If anything is found you get the maintenance menu instead of a fresh install. If nothing is found you'll see:

```
[INFO   ] No existing Striim installation detected - starting the install interview.
```

### 2. Interview

Every decision is collected **once, up front**, with immediate validation (see [the interview](#the-interview-question-by-question)). Nothing requires admin rights yet, and nothing is changed on the machine.

### 3. Plan review

A numbered card lists exactly what will happen. Prerequisites that are already present are listed as "present" / "verify only" — **only missing things get install actions**. Warnings (e.g. the cluster was unreachable during the interview) appear on the card. Approving this card is the only consent the wizard asks for; there are no further per-file or per-step prompts.

```
+------------------------------------------------------------------------
| INSTALL PLAN - Striim Forwarding Agent 5.4.0.6 -> D:\striim\Agent
|  1. Download Striim_Agent_5.4.0.6.zip  (cached: no)
|  2. Download + silently install Microsoft Build of OpenJDK 17  (missing)
|  3. Install Visual C++ 2015-2019 Redistributable x64 14.29 (MSJet requires the 2015-2019 line)  (missing)
|  4. Install Microsoft OLE DB Driver for SQL Server  (missing)
|  5. Extract Forwarding Agent -> D:\striim\Agent
|  6. Add D:\striim\Agent\lib to the system PATH
|  7. Write conf\agent.conf (cluster=MyCluster, server=striim01.example.com, HTTPS)
|  8. Generate keystore via aksConfig.bat  (passwords provided)
|  9. Install JDBC drivers: MariaDB (v2.4.3), PostgreSQL (v42.2.27)
| 10. Register 'Striim Agent' Windows service
| 11. Sync service wrapper.conf JVM args with conf settings
| Warning: cluster auth port 9081 on striim01.example.com was unreachable from this host
+------------------------------------------------------------------------
Proceed? (approval covers all listed downloads and installs) (Y/n):
```

Pressing Enter (or `y`) proceeds; `n` stops with nothing changed:

```
[INFO   ] Stopped at plan review. Nothing was changed.
```

### 4. One UAC prompt

The wizard relaunches itself elevated:

```
[INFO   ] One UAC prompt follows - the elevated process executes the whole plan unattended.
```

Your interview answers ride along in a plan file (`install-plan.json`, next to the script) whose passwords are DPAPI-encrypted (readable only by your own Windows account on this machine); the file is deleted automatically when execution finishes.

### 5. Execute

Numbered steps run unattended. Each step first checks whether its goal is already met before acting, so re-running after a failure is always safe:

```
[INFO   ] Installer v2026.12.09.3 (sha256 3f9a1c0b7e2d) - C:\striim-installer\Install-Striim.ps1
[STEP   ] [1/12] Download required files (4 item(s))
[INFO   ] Downloading Striim_Agent_5.4.0.6.zip via curl.exe...
[SUCCESS]   Done.
[STEP   ] [2/12] Java 17 (Microsoft Build of OpenJDK)
[SUCCESS]   Already present - nothing to do.
```

If a step fails you get a pause menu:

```
[ERROR  ] Step failed: Microsoft OLE DB Driver for SQL Server
[INFO   ] Full log: D:\striim\Agent\logs\install-20260616-101500.log
[R]etry / [S]kip / [A]bort:
```

Critical steps (downloads, Java 17, extraction, configuration, deregistering/removing during upgrade or uninstall) cannot be skipped:

```
[R]etry / [A]bort (critical step - cannot skip):
```

### 6. Verify

Every requirement is re-checked and reported as a summary card, followed by a "next steps" section. The elevated window stays open until you press Enter so you can read the result:

```
==========================================================================
 INSTALL SUMMARY
==========================================================================
 [DONE] Download required files (4 item(s))
 [OK]   Java 17 (Microsoft Build of OpenJDK)
 [DONE] Visual C++ 2015-2019 Redistributable (x64)
 [DONE] Microsoft OLE DB Driver for SQL Server
 [DONE] Extract Striim -> D:\striim\Agent
 [DONE] Copy installer script into the install directory
 [DONE] Add D:\striim\Agent\lib to the system PATH
 [DONE] Write conf\agent.conf
 [DONE] Generate keystore via aksConfig.bat
 [DONE] Install JDBC driver: MariaDB (v2.4.3)
 [DONE] Register 'Striim Agent' Windows service
 [DONE] Sync service wrapper.conf JVM args with conf settings

 Verification:
 [PASS] Windows service 'Striim Agent' registered and wrapper present
 [PASS] Java 17 resolvable (PATH and JAVA_HOME)
 [PASS] Required config props non-empty in conf\agent.conf
 [FAIL] Cluster auth port 9081 reachable
 [PASS] Install drive has >= 10% free disk
 [PASS] Keystore present (aks/sks .jks and .pwd)

 Warnings:
  - cluster auth port 9081 on striim01.example.com was unreachable from this host

 Transcript (send this file to Striim support if anything failed):
   D:\striim\Agent\logs\install-20260616-101500.log

 Next steps:
   Start the service:   Start-Service 'Striim Agent'
   Stop the service:    Stop-Service 'Striim Agent'
   Agent logs:          D:\striim\Agent\logs\
   In the Striim console: once started, the agent appears under Monitor > Agents for cluster 'MyCluster'.
   Install transcript:  D:\striim\Agent\logs\install-20260616-101500.log

Press Enter to close this window:
```

The summary tags are: `[DONE]` (a missing item was just installed), `[OK]` (already present, nothing to do), `[PASS]`/`[FAIL]` (a verify check), `[SKIP]` (a non-critical step you skipped), and `[TODO]` (a step deferred to you).

For a **Node**, the next steps show the server log folder and the web console address (`http://localhost:9080`, or `https://localhost:9081` with HTTPS) instead of the Agent lines.

If a keystore password was skipped in the interview — or uses characters that cannot be passed safely on the command line — the keystore step is **deferred** (`[TODO]` in the summary). The **Next steps** block names the reason (for example `Reason: skipped: MDR password.`) and prints the exact `aksConfig.bat` / `sksConfig.bat` command to run interactively from an elevated prompt after the install finishes. Until it runs, the summary marks starting the service as blocked.

---

## The interview, question by question

The interview is collected in the exact order below. Where a value can be prefilled (from a restored backup or a live config), the default is shown in `[brackets]` and Enter accepts it.

| Question | What you see / Notes |
|---|---|
| **Install profile** | A pick list — `1` Forwarding Agent, `2` Node - First server in cluster, `3` Node - Join an existing cluster. Option 3 has its own interview: see [Joining an existing cluster](#joining-an-existing-cluster). |
| **Striim version** | Defaults to `5.4.0.6`. If the Striim zip for that version is already in `downloads\`, it is used without contacting the release server. Otherwise the wizard checks the release server immediately, so a typo fails in about a second instead of after a long download. Versions below 5.0 are rejected; early 5.0.x builds (before ~5.0.6, the Java 11 era) get a warning and a confirmation. |
| **Install path** | A free-space table of all fixed drives is shown. Enter a drive letter (e.g. `D`) for the standard layout, or type a full path. The 500 MB / 10%-free checks run against the drive you actually picked. |
| **Restore a prior config backup?** *(only when backups exist)* | If `<drive>:\striim_backups\` holds backups, a pick list shows them newest-first with what each contains. The chosen backup's cluster settings become press-Enter defaults; its keystore pair, `log4j*.properties` logging config, and non-default JDBC jars are copied back automatically after extraction. |
| **Cluster settings** | **Agent:** cluster name, a server node hostname/IP, whether HTTPS is enabled, the cluster's HTTP and HTTPS ports (default `9080`/`9081`), an optional Hazelcast port, and whether this host can reach every cluster member directly. The wizard probes the auth port immediately and warns **now** if it's unreachable. **Node:** only the cluster name — a Node is the cluster, so there is no server address or port to probe. |
| **License details** *(Node only)* | `CompanyName`, `LicenceKey`, and `ProductKey` — required for a Node, never asked for an Agent. |
| **MEM_MAX** | JVM max-heap value (e.g. `2048m` or `4g`). Defaults to **65% of physical RAM** rounded to the nearest whole GB (minimum `1g`, or blank if RAM cannot be read), or the existing value when restoring a backup. Press Enter to accept the default, or clear it to skip and keep Striim's own default. |
| **SQL Server Integrated Security?** | If yes, `sqljdbc_auth.dll` is placed in `C:\Windows\System32` for NT (Windows) authentication to SQL Server. Default is no. |
| **JDBC drivers** *(Agent only)* | A multi-select checklist (e.g. `1,4`, `all`, or Enter for none). Manual-path drivers prompt for a vendor jar/dir, validated immediately. |
| **Windows service?** | Registers `Striim Agent` (`com.webaction.agent.Agent`) for an Agent, or `Striim` (`com.webaction.runtime.Server`) and `Derby` for a Node, as Windows services using the quoted full Java 17 path. Default is yes. With an Oracle/PostgreSQL repository, Derby is registered but disabled. |
| **Metadata repository type** *(Node only)* | `Derby` (bundled, default), `Oracle`, or `Postgres`. Oracle and Postgres ask for the connection details — see [Metadata repository (Node)](#metadata-repository-node). |
| **Keystore passwords** | Optional. **Agent:** keystore and cluster `sys` passwords. **Node:** keystore, `sys`, `admin`, and the metadata repository (MDR) database password. Provide all of them using command-line-safe characters (letters, digits, and `@#$*_+-[]{}:./?~`) and keystore generation runs automatically. If one is skipped or uses other characters, the wizard says which and offers to re-enter them; declining defers keystore generation to run interactively after the install. Input is masked, and passwords are never written to disk in plaintext. |

### Picking the install profile

```
Install profile:
  [1] Forwarding Agent
  [2] Node - First server in cluster
  [3] Node - Join an existing cluster
Select 1-3:
```

- **1 — Forwarding Agent:** the agent that connects to an existing Striim cluster.
- **2 — Node - First server in cluster:** a standalone Striim server, which becomes the first server of its cluster.
- **3 — Node - Join an existing cluster:** installs a **new** Striim Node on this machine and joins it to a cluster that is already running. See [Joining an existing cluster](#joining-an-existing-cluster).

### Choosing the Striim version

```
Striim version to install [5.4.0.6]:
[INFO   ] Checking the release server: https://striim-downloads.striim.com/Releases/5.4.0.6/Striim_Agent_5.4.0.6.zip
[SUCCESS] Version 5.4.0.6 is available on the release server.
```

If the Striim zip is already staged in `downloads\` (an [offline bundle](#offline--air-gapped-installs), or a previous run's cache), the server isn't contacted at all:

```
[SUCCESS] Found Striim_Agent_5.4.0.6.zip in C:\striim-installer\downloads - using the staged download (release server not checked).
```

The check has two other outcomes, each with its own default:

```
[WARN   ] Striim 5.4.0.9 was not found on the release server (HTTP 404). Check the version number.
Use this version anyway (only if you have a pre-staged downloads\ bundle)? (y/N):
```

```
[WARN   ] Could not check 5.4.0.6 against the release server: could not connect (curl exit 6). The download step will show whether it exists.
Continue with 5.4.0.6? (Y/n):
```

The first means the version almost certainly doesn't exist (default **No**). The second means the check itself couldn't run — no internet, DNS, proxy — which says nothing about the version (default **Yes**).

### Choosing the install path

A free-space table is shown first:

```
Drive         Free      Total   Note
C:         42.7 GB    127.0 GB   (system)
D:        612.3 GB    931.5 GB

Install path [C:\striim\Agent]  (pick a letter, e.g. 'D', or type a full path):
```

A bare letter expands to the standard layout (`D:\striim\Agent` for an Agent, `D:\striim` for a Node). Drives under 500 MB or 10% free trigger a confirm prompt; a Node on a drive with under 15 GB free gets an advisory (non-blocking) warning.

### Restoring a prior backup (only shown when backups exist)

```
Prior Striim config backups found under striim_backups\ - restore settings from one?
  [1] uninstall_5.4.0.6_20260601-093000  (config + keystore + 2 extra jar(s))  Backed up from D:\striim\Agent on 2026-06-01 09:30:00
  [2] reinstall_5.3.0.5_20260415-140000  (config)  Backed up from D:\striim\Agent on 2026-04-15 14:00:00
  [3] (none - answer everything fresh)
Select 1-3:
```

The keystore is only restored when the cluster name still matches the backup's. If you change the cluster name, the wizard warns and generates a fresh keystore instead:

```
[WARN   ] Cluster name differs from the backup's ('OldCluster') - the backed-up keystore belongs to that cluster and will NOT be restored; a new one will be generated.
```

### Cluster connection settings

**Agent:**

```
Cluster name: MyCluster
Striim server node address (hostname or IP): striim01.example.com
Is HTTPS enabled on the cluster? (Y/n): y
Cluster HTTP port [9080]:
Cluster HTTPS port [9081]:
Hazelcast port (Enter to leave at the cluster default):
Can this host reach every cluster member directly? (answer n behind a load balancer or Kubernetes NodePorts) (Y/n):
[SUCCESS] Cluster auth port 9081 on striim01.example.com is reachable.
```

Change the ports when the cluster is reached through Kubernetes NodePorts, a load balancer, or a port-remapping proxy. Answering **n** to the last question writes `striim.hazelcast.client.smartrouting=false`, which is required whenever cluster members aren't directly reachable. On a reinstall or upgrade, all of these default to the values in the existing `agent.conf`.

**Node** (option 2): only `Cluster name:` is asked. The Node is the cluster, so there's nothing to probe.

If the Agent probe fails you can still continue:

```
[WARN   ] Cannot reach striim01.example.com on auth port 9081 from this host right now. Fix your firewall/VPN - you can continue anyway. (FYI for your network team: the agent also needs inbound TCP 5701 (Hazelcast) and outbound TCP 49152-65535.)
```

The server address may be a comma-separated list for HA clusters; the probe passes when **any** listed address answers.

### JDBC drivers (Agent only)

```
JDBC drivers to install into lib\:
  [1] MariaDB (v2.4.3)
  [2] MySQL / MemSQL (Connector/J 8.0.30)
  [3] Oracle Instant Client (for OJet)
  [4] PostgreSQL (v42.2.27)
  [5] HP NonStop (manual path to t4sqlmx.jar)
  [6] Teradata (manual dir with terajdbc4.jar + tdgssconfig.jar)
  [7] Vertica (manual path to vertica-jdbc-*.jar)
Select drivers (e.g. '1,4'), 'all', or Enter for none:
```

Options 1–4 are auto-downloaded. Options 5–7 require a vendor jar you supply; the wizard prompts for the path and validates it at interview time:

```
[Teradata (manual dir with terajdbc4.jar + tdgssconfig.jar)] Enter the directory containing terajdbc4.jar + tdgssconfig.jar (or 'skip'):
```

### Service and keystore

```
Register Striim as a Windows service? (Y/n): y

Keystore setup (skip any to run the keystore script yourself at the end):
Agent keystore password (press Enter to skip)
Cluster 'sys' user password (press Enter to skip)
[SUCCESS] Keystore passwords accepted - the keystore will be generated automatically.
```

For a **Node**, the metadata repository type is picked first (see [Metadata repository (Node)](#metadata-repository-node)), then four passwords: `Node keystore password`, `Cluster 'sys' user password`, `Cluster 'admin' user password`, and `MDR (<type>) database password`.

| Script | Flags the wizard passes |
|---|---|
| `aksConfig.bat` (Agent) | `-k` keystore, `-p` sys |
| `sksConfig.bat` (Node) | `-k` keystore, `-s` sys, `-a` admin, `-t` MDR type, `-p` MDR password; plus `-m` (metering password, set to the MDR password) for an Oracle/PostgreSQL repository |

All of a Node's values are required for the unattended run: `sksConfig.bat` turns any omitted option into a literal `"`, which aborts with `Unsupported MDR type: "` or stores `"` as a password.

Use only command-line-safe characters: letters, digits, and `@#$*_+-[]{}:./?~`. Not allowed: `!`, `%`, `&`, `^`, `=`, `,`, `;`, `(`, `)`, quotes, or spaces. If a password is blank or uses one of those, the wizard names which one (never the password or its characters) and offers to re-enter:

```
[WARN   ] Keystore generation would be deferred - skipped: MDR password.
Re-enter the keystore passwords now? (Y/n):
```

Answering **n** defers keystore generation. The plan card and the end-of-run summary repeat the reason, and the summary prints the `aksConfig.bat` / `sksConfig.bat` command to run interactively from an elevated prompt.

The keystore step also reads the script's output: Striim's keystore scripts exit with code 0 even when they abort, so a line containing `aborting`, `Usage:` or `Invalid Option` fails the step, and any keystore file that attempt wrote is removed so a re-run doesn't mistake it for a finished keystore.

### Metadata repository (Node)

After the cluster name and licence, a Node asks where its metadata repository (MDR) lives:

```
Metadata repository (MDR) type:
  [1] Derby (bundled with the Node - default)
  [2] Oracle
  [3] Postgres
Select 1-3:
```

**Derby** needs nothing more: the bundled Derby service is registered and Striim depends on it.

**Oracle or Postgres** asks for the connection, using the formats from Striim's *Configuring Striim's metadata repository* documentation:

```
Postgres metadata repository connection
  The repository database, user and tables must already exist: run DefineMetadataReposPostgres.sql and
  DefineMeteringReposPostgres.sql (shipped in the Striim conf\ folder) on the database first.
  Location format: <host>:<port>/<database>, e.g. 192.0.2.100:5432/striimrepo (several hosts: host1,host2:5432/striimrepo)
Repository location (press Enter to skip and configure it after the install): 10.0.0.25:5432/striimrepo
Repository database name [striimrepo]:
Repository user [striim]:
[SUCCESS] Repository port 5432 on 10.0.0.25 is reachable.
```

| | Postgres | Oracle |
|---|---|---|
| Location format | `<host>:<port>/<database>` | `jdbc:oracle:thin:@<host>:<port>/<service name>` or `...:<SID>` |
| Default user | `striim` | `striimrepo` |
| SQL scripts to run first | `DefineMetadataReposPostgres.sql`, `DefineMeteringReposPostgres.sql` | `DefineMetadataReposOracle.sql`, `DefineMeteringReposOracle.sql` |

The wizard then:

- writes `MetadataDb`, `MetaDataRepositoryLocation`, `MetaDataRepositoryDBname` and `MetaDataRepositoryUname` to `startUp.properties` — the password goes only into the keystore;
- passes the type and password to `sksConfig.bat`;
- removes Striim's service dependency on Derby, stops Derby and sets it to **Disabled** (it stays registered, so uninstall still removes it);
- re-checks the repository port during verification, and reminds you in the summary that the repository tables must exist before the first start.

The wizard does **not** create the repository tables (that needs database admin rights on the database host) and does not configure SSL to the repository — set `PostgresMDRCertPath`, or the Oracle SSL URL plus `OracleMDRTrustStore` / `OracleMDRTrustStoreType`, in `startUp.properties` yourself. The Oracle and PostgreSQL JDBC drivers ship with Striim, so nothing extra is downloaded (offline bundles work unchanged).

**Skipping:** press Enter at `Repository location` to keep the choice of Oracle/Postgres but configure it later. Nothing is written for the external repository, `startUp.properties` stays on Derby, the keystore is deferred, and the summary prints the four properties to set, the SQL scripts to run, and the `sc.exe` / `Set-Service` commands to retire Derby (dependency first — disabling Derby alone stops Striim from starting).

### Joining an existing cluster

Option **3 — Node - Join an existing cluster** follows Striim's *Adding a server to a cluster in Microsoft Windows*. It installs a **new** Node on this machine and joins it to a running cluster. Nothing is installed on, or changed on, the existing servers. Choosing it shows:

```
!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
  ADD A NEW SERVER TO AN EXISTING CLUSTER
  This installs a NEW Striim Node on THIS machine and joins it to a cluster that is
  already running. It does not install anything on, or change, the existing servers -
  if the cluster uses TCP/IP discovery you will be given one line to add on each of them.

  You need these 3 files from the first server's striim\conf folder:
    sks.p12 (or sks.jks), sksKey.pwd, startUp.properties
  Copy them to this machine, or use a network path (e.g. \\node1\c$\striim\conf).
  They hold secrets - delete your copies after the install.
  This server must run the same Striim version as the cluster.
!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
Create a NEW Node here and join it to an existing cluster? (Y/n):
Folder with sks.p12, sksKey.pwd and startUp.properties (Enter to go back):
```

A network path needs admin rights on the first server. Pressing Enter at the folder prompt returns to the profile menu; a folder missing any of the files is named and asked again.

From the copied `startUp.properties` the wizard reads the cluster name, licence, repository type and discovery settings, and warns if there is no `LicenceKey` (a multi-server cluster can't use a trial licence) or if the repository is Derby on the first server (Striim recommends Oracle/PostgreSQL for clusters; check `MetaDataRepositoryLocation` points at the first server, not `localhost`). It then asks only for:

- the Striim version (it must match the cluster) and install path;
- **this server's IP address**, prefilled from the adapter on the default route;
- `MEM_MAX` for this server (defaults to the first server's value);
- Integrated Security, and whether to register the Windows service.

There are no cluster, licence, repository or keystore-password questions — those come from the copied files. The plan card is marked:

```
| NEW SERVER: installs a new Node on THIS machine and joins existing cluster 'MyCluster'.
|             Nothing is installed on or changed on the existing servers.
```

During execution the wizard:

- copies the three files into `conf\` (they were copied into the working folder before the UAC prompt, because an elevated process can't see your mapped drives) and then deletes its own copies;
- sets `Interfaces` to this server's IP if the first server sets it, and — if the cluster uses `IsTcpIpCluster=true` — sets `ServerNodeAddress` to the existing list plus this IP;
- registers the service with `setupWindowsService.ps1 -noderby` (no Derby on added servers) and treats a missing Derby as correct;
- does **not** run `sksConfig.bat` or any repository setup — the cluster's keystore and repository are reused.

With TCP/IP discovery it also checks that port 5701 answers on the existing servers. The summary then lists what to finish on the existing servers: the exact `ServerNodeAddress=...` line to set on **every** server (it must be identical everywhere) followed by a restart, opening TCP 5701 between all servers, checking clocks are in sync, updating `LicenceKey` everywhere if Striim issued a new one, and confirming the new server on the cluster's Monitor page.

Reinstalls and upgrades of a joined server keep it registered without Derby. A clean reinstall through the full interview means picking option 3 again, with the three files.

---

## What gets installed

Only the items that are **missing** are installed — anything already present is verified and left alone.

| Component | Detail |
|---|---|
| Striim Agent / Node | Official release zip, extracted to your chosen install path (the single top-level wrapper folder is flattened). The zip is unpacked into a temporary folder first and merged in, so folders that already exist in the install path (such as `logs\`, which the transcript creates) are merged rather than causing a failure. |
| Java 17 | Microsoft Build of OpenJDK 17 (MSI, silent, `ADDLOCAL=FeatureMain,FeatureEnvironment,FeatureJavaHome`). Sets machine-wide `PATH` and `JAVA_HOME`. Existing Java installs are detected via PATH, `JAVA_HOME`, and the registry; if another Java would win on PATH, the wizard tells you exactly which one and how to fix it. |
| Visual C++ 2015–2019 Redistributable (x64), 14.28.29914+ | Detected via the registry (fast, no side effects). MSJet's native DLLs expect the 2015–2019 runtime line; if a 2015–2022 (14.30+) runtime is already installed the wizard warns and continues (the 14.x runtime upgrades in place, so 2015–2019 can't be installed alongside it). |
| Microsoft OLE DB Driver for SQL Server | Required for MSJet (installed silently with `IACCEPTMSOLEDBSQLLICENSETERMS=YES`). Already-installed versions outside the known-good list (`18.2.3.0`, `18.7.4.0`) produce a warning, not a block. |
| `sqljdbc_auth.dll` | → `C:\Windows\System32` (only if you chose Integrated Security). Striim does not ship this file. The wizard looks in `downloads\`, the script folder and `lib\` (either `sqljdbc_auth.dll` or Microsoft's `mssql-jdbc_auth-*.x64.dll` name), and otherwise extracts it from Microsoft's `mssql-jdbc_auth.zip` (JDBC 12.10.0, from GitHub) — downloaded at plan time, or taken from an offline bundle. |
| System PATH | `<install>\lib` is appended to the machine PATH (deduplicated; removed again on uninstall). |
| Configuration | `conf\agent.conf` (Agent: cluster name, server address, HTTPS flag, HTTP/HTTPS/Hazelcast ports, smart routing) or `conf\startUp.properties` (Node: company/license/product keys, cluster name, and the `MetadataDb` / `MetaDataRepository*` properties for an Oracle/PostgreSQL repository; a joining Node gets the first server's file with `Interfaces` / `ServerNodeAddress` adjusted), plus `MEM_MAX`/`MEM_MIN` if provided (`MEM_MAX` defaults to 65% of physical RAM rounded to the nearest whole GB, minimum `1g`, or the backed-up value when restoring). Existing files are edited in place — properties are set or uncommented, never duplicated. The matching service `wrapper.conf` JVM args are kept in lockstep (see [Update Striim settings](#maintenance-menu-existing-installs)). |
| JDBC drivers | Selected jars → `<install>\lib\`. The Oracle Instant Client (for OJet) is version **21.6**, the version Striim requires for OJet; it is extracted to `<install>\oracle_instant_client\instantclient_21_6`, which `NATIVE_LIBS` in `agent.conf` points at and which is added to the machine PATH (Striim's instructions require both). It is counted as installed only when all of that is true, so **[2] Add/refresh JDBC drivers** repairs a missing, outdated or off-PATH client. |
| Windows service | `Striim Agent` (`com.webaction.agent.Agent`) for an Agent, or `Striim` (`com.webaction.runtime.Server`) and `Derby` for a Node, registered via Striim's official service-wrapper package (yajsw) for your exact version. Before registering, the wizard rewrites `wrapper.java.command` in the shipped `wrapper.conf.*` templates (`wrapper.conf.agent`, `wrapper.conf.server`, `wrapper.conf.derby`) from bare `java` to the full Java 17 `java.exe` path, so every registered service starts with a quoted full-path `ImagePath`. During service setup, `JAVA_HOME` is temporarily pointed at the JDK 17 directory only when `<home>\bin\java.exe` exists (otherwise unset so yajsw's installer falls back to `PATH`), and restored afterwards. After setup, any existing registration belonging to this install (matching `-Dwrapper.config` inside this install's service config folder) that still uses a bare `java.exe` or an unquoted path with spaces is repaired to the quoted full path, and all expected services (including `Derby` on a Node) are verified. A Node joining an existing cluster is registered with `setupWindowsService.ps1 -noderby`; a Node with an Oracle/PostgreSQL repository has Derby disabled and Striim's dependency on it removed. |
| Keystore | Generated via Striim's `aksConfig.bat` (Agent: keystore + `sys` passwords) / `sksConfig.bat` (Node: keystore + `sys` + `admin` passwords, MDR type and password), or deferred to run interactively if any value is skipped or contains characters outside the command-line-safe set. A joining Node uses the cluster's copied keystore instead. |
| The installer itself | A copy of `Install-Striim.ps1` is placed in the install directory so future maintenance runs can be launched right from there. |

All downloads are fetched with `curl.exe` (resume + automatic retries), falling back to BITS and then a direct HTTPS stream on systems without curl. TLS 1.2 is enabled for the run, which older Windows PowerShell 5.1 hosts need. Interrupted downloads land in `<name>.partial` and resume where they left off. If a file can't be downloaded, the error names the exact path where an offline copy was expected.

---

## Network requirements

Give this list to your network/firewall team:

| Direction | Port | Purpose |
|---|---|---|
| Outbound (agent → Striim server) | TCP `9081` (HTTPS) or `9080` (HTTP) | Cluster authentication |
| Inbound (Striim server → agent) | TCP `5701` | Hazelcast cluster communication |
| Outbound (agent → Striim server) | TCP `49152–65535` | Ephemeral data ports |
| Outbound (install time only) | TCP `443` | Downloads: `striim-downloads.striim.com`, `aka.ms`, `go.microsoft.com`, `github.com` (`sqljdbc_auth`), and for Agent JDBC drivers `repo1.maven.org`, `download.oracle.com`, `jdbc.postgresql.org` — plus the hosts these redirect to. `raw.githubusercontent.com` to fetch the script itself. |

For a **Node**:

| Direction | Port | Purpose |
|---|---|---|
| Inbound (browsers, agents → Node) | TCP `9080` / `9081` | Web console and agent authentication |
| Between all servers in a cluster (both directions) | TCP `5701` | Hazelcast cluster communication |
| Outbound (Node → repository database) | The database port, e.g. `5432` / `1521` | Oracle/PostgreSQL metadata repository |

The wizard probes the Agent's cluster auth port, an external repository's port, and (when joining a TCP/IP cluster) port 5701 on the existing servers during the interview, and re-checks during final verification, so a firewall problem is surfaced immediately rather than as a mysteriously absent agent.

---

## Command-line parameters

Running with no parameters starts the normal wizard. Parameters exist for the offline workflow and for the wizard's own internals:

| Parameter | Purpose |
|---|---|
| `-DownloadOnly` | Download everything into `downloads\` and exit — no install. Requires `-Version` and exactly one of `-Agent` / `-Node`. |
| `-Agent` | With `-DownloadOnly`: bundle Forwarding Agent files. |
| `-Node` | With `-DownloadOnly`: bundle Node files. |
| `-Version <x.y.z.b>` | Target Striim version (e.g. `5.4.0.6`). Used by `-DownloadOnly`; otherwise it's the interview default. |
| `-PlanFile <path>` | Internal — used by the wizard's own elevated relaunch. You never pass this yourself. |
| `-NoRun` | Internal — loads functions without executing anything (used by the test suite). |

---

## Offline / air-gapped installs

**On an internet-connected machine**, bundle everything:

```powershell
.\Install-Striim.ps1 -DownloadOnly -Agent -Version 5.4.0.6    # Forwarding Agent bundle
.\Install-Striim.ps1 -DownloadOnly -Node  -Version 5.4.0.6    # Node bundle
```

This fills `downloads\` and writes `downloads\manifest.json` — a file list with sizes and SHA-256 hashes so the receiving side can validate the bundle. You'll see a per-file log and a summary:

```
[SUCCESS] Bundle complete: 6 file(s) in C:\stage\downloads; manifest at C:\stage\downloads\manifest.json.
[INFO   ] Copy this whole directory (script + downloads\) to the offline machine and run the script normally.
```

If any download fails, re-run the same command; completed files are kept and partial files resume.

Bundles contain the Striim zip, the service wrapper zip, Java 17, the VC++ runtime, the OLE DB driver and `mssql-jdbc_auth.zip` (Integrated Security), plus — for an Agent bundle — the MariaDB, MySQL and PostgreSQL drivers and the Oracle Instant Client. HP NonStop, Teradata and Vertica drivers are always supplied by you.

**On the offline machine**, copy the whole directory (the script plus `downloads\`) to a folder you can write to, such as `C:\striim-installer`, and run the script normally:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-Striim.ps1
```

Cached files are used without any network access:

- At the version prompt you see `Found Striim_<version>.zip in ...\downloads - using the staged download (release server not checked).` If you see `Could not check <version> against the release server` instead, the wizard isn't finding the bundle.
- The plan card shows `cached: yes`, and the download step reports `Already present - nothing to do`.
- The script can sit beside `downloads\` or inside it — a folder named `downloads` that contains `manifest.json` is recognised as the bundle itself.

The wizard does not check the bundle's hashes on its own. To confirm nothing was damaged in transit, run this from the bundle folder; every line should start with `OK`:

```powershell
$m = Get-Content .\downloads\manifest.json -Raw | ConvertFrom-Json
foreach ($f in $m.Files) {
    $h = (Get-FileHash ".\downloads\$($f.Name)" -Algorithm SHA256).Hash
    '{0}  {1}' -f $(if ($h -eq $f.Sha256) { 'OK ' } else { 'BAD' }), $f.Name
}
```

A bundle covers one Striim version and one profile. `-DownloadOnly` needs a Windows machine.

---

## Maintenance menu (existing installs)

Re-running the script on a machine that already has Striim opens the maintenance menu instead of the install interview. You pick the install first — the list always ends with a manual entry, for an install the wizard didn't find (for example a non-standard path whose service is no longer registered):

```
Striim installs found - pick one:
  [1] D:\striim\Agent  (Agent, 5.4.0.6, service: Running)
  [2] C:\striim  (Node, 5.4.0.6, service: Stopped)
  [3] Enter a path not listed above
Select 1-3:
```

A typed path that holds no install offers to start a fresh install there instead.

The menu itself, with a live header line showing the detected profile, version, path, and service state:

```
Existing Striim Agent 5.4.0.6 at D:\striim\Agent (service: Running)
  [1] Verify install health
  [2] Add/refresh JDBC drivers
  [3] Update Striim settings
  [4] Manage service
  [5] Clean reinstall
  [6] Upgrade version
  [7] Uninstall
  [8] New install (full interview - another path, or over this install)
  [0] Exit
Select:
```

| Option | What it does |
|---|---|
| **1 — Verify install health** | Runs every requirement check (service, Java 17, config, cluster reachability, disk space) and prints the report card. **Changes nothing** — safe to run any time, no admin needed. |
| **2 — Add/refresh JDBC drivers** | The same multi-select driver checklist as the install interview, then a mini-plan, one UAC prompt, driver placement, and a service restart so the new jars are picked up. Selecting nothing exits with `No drivers selected.` |
| **3 — Update Striim settings** | Re-asks the cluster settings, server address, HTTPS, and JVM heap, then rewrites **both** `agent.conf` **and** the service `wrapper.conf`, and restarts the service. See [Conflict-aware settings update](#conflict-aware-settings-update-option-3) below. |
| **4 — Manage service** | Shows the live service status, the account it runs under, and its PID, then lets you **Start**, **Stop**, or **Restart** the service from inside the wizard. See [Manage service](#manage-service-option-4) below. |
| **5 — Clean reinstall** | First offers the same config backup as uninstall (default **yes**, to `<drive>:\striim_backups\reinstall_<version>_<timestamp>\`), then stops the service, clears the install directory — **always preserving** `downloads\`, `logs\`, `oracle_instant_client\`, and the installer scripts — and runs the full interview and install again. The install path and version default to the existing install's. With the backup taken, custom JVM options from the old `wrapper.conf` are copied into the new one, as for an upgrade. |
| **6 — Upgrade version** | The official upgrade procedure as one plan. Settings are read from the live config **before anything is touched**; the wizard then backs everything up to `<drive>:\striim_backups\upgrade_<oldversion>_<timestamp>\` (mandatory), stops and deregisters the old service (the wrapper is version-specific), cleans the directory, installs the new version, restores your keystore, log4j logging config, and non-default JDBC jars, carries forward customised `agent.conf` settings, rewrites the new `wrapper.conf.*` templates with the full Java 17 path, re-registers the service (repairing any remaining bare-`java.exe` registration belonging to this install, such as `Derby` on a Node), and copies your custom JVM options from the old `wrapper.conf` into the new one. See [Upgrade](#upgrade-version-option-6) below. |
| **7 — Uninstall** | Full removal — see [Uninstalling](#uninstalling). |
| **8 — New install** | Runs the full install interview even though an install was detected — for a second copy on another path, the other profile, or rebuilding a broken install. If the path you pick is the detected install's own path, the wizard switches to a clean-reinstall plan automatically (with the backup offer). |

All write actions go through the same plan card and single-UAC handoff as a fresh install, ending with `Proceed?`:

```
[SUCCESS] Cluster auth port 9081 on striim01.example.com is reachable.

+------------------------------------------------------------------------
| DRIVERS PLAN - Striim Forwarding Agent 5.4.0.6 -> D:\striim\Agent
|  1. Install JDBC drivers: PostgreSQL (v42.2.27)
|  2. Restart 'Striim Agent' service if registered
+------------------------------------------------------------------------
Proceed? (Y/n):
```

### Conflict-aware settings update (option 3)

The service wrapper bakes JVM args into `wrapper.conf` at install time and otherwise silently overrides `agent.conf` at startup. Option 3 surfaces where the two files disagree, defaults each prompt to the `agent.conf` value, and pressing Enter resolves the conflict by syncing both files:

```
--- Connection settings ---
Cluster name [MyCluster]:
Striim server node address (hostname or IP) [striim01.example.com]:
Is HTTPS enabled on the cluster? (Y/n):

--- JVM / Memory ---
  agent.conf:   2048m
  wrapper.conf: 4096m  <- conflict
Max heap (MEM_MAX) [2048m]:
```

`MEM_MIN` is only prompted for when it conflicts. If you enter a `MEM_MIN` larger than `MEM_MAX`, the wizard refuses to write a JVM-crashing config and re-asks:

```
[WARN   ] MEM_MIN (4096m) must be <= MEM_MAX (2048m). Re-enter both.
```

Use this when the agent points at the wrong cluster, the server address changed, or heap/cluster settings aren't taking effect.

### Manage service (option 4)

```
--- Service: Striim Agent ---
  Status:  Running
  Account: LocalSystem
  PID:     12345

  [1] Start
  [2] Stop
  [3] Restart
  [0] Back
Select:
```

Each action takes one UAC prompt and rides the same plan engine. No-ops (starting an already-running service, etc.) and transitional states (`Start Pending`, `Stop Pending`, …) are caught before any prompt. Stop force-kills a hung yajsw wrapper `java.exe` process after a 30 s timeout.

### Upgrade version (option 6)

```
Installed version: 5.4.0.6. Enter the version to upgrade to.
Striim version to install [5.4.0.6]: 5.5.0.1
```

If the target isn't newer than the installed version, you're warned and asked to confirm. The agent keeps its cluster identity — no keystore re-enrollment, no retyped settings — because the keystore, log4j logging config, and non-default jars are restored from the mandatory pre-upgrade backup. Settings you customised in `agent.conf` (for example non-default ports or `smartrouting`) are carried forward too, with your interview answers taking precedence.

**Upgrading an Agent to 5.4.2 or later (keystore conversion).** Starting with 5.4.2, Striim requires the agent keystore in PKCS12 format (FIPS 140-2). If the target version is 5.4.2 or later and the agent still has only `conf\aks.jks`, the wizard asks before building the plan:

```
Convert the agent keystore to PKCS12 during the upgrade? (Y/n)
```

Answering **y** adds a step that runs the new version's `bin\migrateAgentKeystore.bat` (aks.jks -> aks.p12) after the keystore is restored and before the service is registered and started. The step passes once `conf\aks.p12` exists; if the script prompts, answer in the same window. The original `aks.jks` stays in the pre-upgrade backup for rollback. Answering **n** leaves the JKS keystore in place, adds a warning to the plan, and the verify phase reports `Agent keystore is PKCS12 (conf\aks.p12, required for 5.4.2+)` as failed until you run the script yourself from an elevated prompt.

**OJet agents.** The Oracle Instant Client folder (`oracle_instant_client\`) is kept through the clean, so `NATIVE_LIBS` stays valid. Upgrades also re-check it as a driver step: a client that is already correct is left alone, and one that is missing, a different version, or missing from the machine PATH is re-installed (its zip is downloaded, or taken from an Agent offline bundle). Verification then reports `Oracle Instant Client instantclient_21_6 (NATIVE_LIBS) present and on PATH`. The new wrapper templates are updated with the full Java 17 path before re-registration, and any remaining bare-`java.exe` service registration belonging to the install (such as `Derby` on a Node) is repaired to the quoted full path.

**JVM options in `wrapper.conf`.** The service's `wrapper.conf` is version-specific, so the upgrade deletes the old one and the new version's setup script generates a fresh one. The old file is saved in the backup, and after the new service is registered the wizard compares the two files' `wrapper.java.additional.N` lines:

- Options the new file doesn't have — for example `-Duser.timezone=UTC` or your own `-XX:` tuning — are copied in. The log lists them by name only (`-Duser.timezone`), never their values, since a JVM option can carry a password.
- Options the new version also sets, but to a different value, keep the **new** value (the release may have changed it deliberately). A warning names them and the backup file, so you can restore an old value by hand.
- Max/min heap, cluster name and server address are not copied: they're synced from `agent.conf` / `startUp.properties` as on any install.

A marker comment in the new `wrapper.conf` stops a re-run from copying the options twice. Other `wrapper.*` settings (not JVM options) are not carried forward.

---

## Uninstalling

Choose **[7] Uninstall** from the maintenance menu. Before anything happens, you answer three questions (all unelevated):

```
Back up agent.conf, the keystore pair, log4j config, service wrapper.conf, and non-default lib\ jars to C:\striim_backups\uninstall_5.4.0.6_20260616-101500 first? (Y/n): y
Keep the downloads\ cache (useful for a future reinstall; it will move next to the backup dir)? (Y/n): y
Also remove sqljdbc_auth.dll from System32? Other SQL tooling on this box may use it. (y/N): n
```

1. **Back up first?** (default **yes**) — copies your config file, the keystore pair, the `log4j*.properties` logging config, the service `wrapper.conf`, and any non-default JDBC jars to `<drive>:\striim_backups\uninstall_<version>_<timestamp>\`, with a `backup-manifest.txt` listing what was saved. Any backup in `striim_backups\` is offered for restore the next time you run an install on the machine.
2. **Keep the `downloads\` cache?** (default **yes**) — moves it next to the backup folder for a future reinstall.
3. **Also remove `sqljdbc_auth.dll` from System32?** (default **no**) — other SQL tooling on the machine may use it.

You then see a **scope card** stating exactly what will be removed and what will be kept, and the final confirmation **defaults to No** — pressing Enter cancels with nothing changed:

```
+------------------------------------------------------------------------
| UNINSTALL PLAN - Striim Forwarding Agent 5.4.0.6 at D:\striim\Agent
| Will REMOVE:
|   - Windows service 'Striim Agent' (stopped, then deregistered)
|   - D:\striim\Agent (entire directory: conf\, lib\, bin\, logs\, modules\, downloads\ ...)
|   - D:\striim\Agent\lib entry on the machine PATH
| Will KEEP:
|   - Backup of config, keystore, log4j, service wrapper.conf, and non-default jars -> C:\striim_backups\uninstall_5.4.0.6_20260616-101500
|   - downloads\ cache -> C:\striim_backups\uninstall_5.4.0.6_20260616-101500_downloads
|   - C:\Windows\System32\sqljdbc_auth.dll (other SQL tooling may use it)
|   - Shared components: Java 17, VC++ redistributable, MS OLE DB driver (manual removal hints in the summary)
+------------------------------------------------------------------------
Remove this Striim Forwarding Agent and its Windows service? (y/N):
```

Cancelling prints `Uninstall cancelled. Nothing was changed.`

What removal does, in order: backup → stop the service (force-killing the wrapper process if it hangs past 30 s) → deregister the service (via the bundled `uninstallService.bat`, falling back to `sc.exe delete`) → delete the install directory → remove the `lib` entry (and, on an OJet agent, the Instant Client folder) from the machine PATH → (optionally) remove `sqljdbc_auth.dll`.

On a **Node**, the `Derby` service is stopped and deregistered as well — after `Striim`, which depends on it — and the scope card lists it. Only a Derby belonging to this install is touched (its registered command line points inside this install's service folder); another Striim install's Derby on the same machine is left alone with a warning. Uninstall also cleans up a Derby orphaned by an earlier version of this wizard.

After removal, the summary lists what was kept and the one-line manual removal hints for the shared components:

```
 Kept on this machine:
  Backup:    C:\striim_backups\uninstall_5.4.0.6_20260616-101500
  Downloads: C:\striim_backups\uninstall_5.4.0.6_20260616-101500_downloads

 Shared components deliberately left in place (other software may depend on them):
  - Java 17 (Microsoft Build of OpenJDK): Settings > Apps > "Microsoft Build of OpenJDK 17" > Uninstall
  - Visual C++ 2015-2019 Redistributable (x64): Settings > Apps > "Microsoft Visual C++ 2015-2019 Redistributable (x64)" > Uninstall
  - Microsoft OLE DB Driver for SQL Server: Settings > Apps > "Microsoft OLE DB Driver for SQL Server" > Uninstall

 Uninstall transcript: C:\striim_backups\uninstall-20260616-101500.log
```

The uninstall transcript is written to `<drive>:\striim_backups\uninstall-<timestamp>.log` (the install directory's `logs\` folder is itself being removed, so the transcript lives beside the backup).

---

## Logs and transcripts

| File | What it is |
|---|---|
| `<install>\logs\install-YYYYMMDD-HHmmss.log` | Complete transcript of every install/maintenance execution: each step, each command, each warning, starting with the installer version and hash. **Attach this file when contacting Striim support.** Passwords are never written to it. The interview itself runs before elevation and is not in the transcript; the plan card's warnings and any deferral reason are. |
| `<drive>:\striim_backups\uninstall-YYYYMMDD-HHmmss.log` | The uninstall transcript. |
| `<install>\logs\` | Striim's own runtime logs once it's started (a Node writes `striim.server.log`). |
| `<install>\conf\windowsService\yajsw_server\log\wrapper.log` / `...\windowsAgent\yajsw_agent\log\wrapper.log` | The service wrapper's log — check it when the service won't start and Striim's own logs are empty. |
| `downloads\manifest.json` | File list + SHA-256 hashes for an offline bundle. |
| `<drive>:\striim_backups\<flow>_<version>_<timestamp>\backup-manifest.txt` | Lists everything saved in a config backup. |

The transcript path is printed in the summary card at the end of every run, and again on any failure.

---

## Troubleshooting

### Script won't start

| Symptom | Fix |
|---|---|
| *"running scripts is disabled on this system"* | Launch exactly as shown in [Quick start](#quick-start): `powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-Striim.ps1`. This affects only this one invocation; it does not change machine policy. |
| Security warning about an internet-downloaded file | `Unblock-File -Path .\Install-Striim.ps1`, then run again. |
| *"Striim requires 64-bit Windows. This system is 32-bit."* | The wizard refuses 32-bit systems — Striim does not support them. |

### Interview-time problems

| Symptom | Fix |
|---|---|
| *"Striim \<version\> was not found on the release server (HTTP 404)"* | Almost always a typo — double-check against your Striim release notes (format `5.4.0.6`). |
| *"Could not check \<version\> against the release server: could not connect"* | No internet, DNS or a proxy blocked the check; it says nothing about the version. Press Enter to continue. On an offline host with a bundle this means the bundle isn't being found — see [offline installs](#offline--air-gapped-installs). |
| *"Keystore generation would be deferred - skipped: …"* / *"… cannot be passed on the command line: …"* | A keystore password was left blank or uses a character outside `@#$*_+-[]{}:./?~` (letters and digits are fine; `!` is the usual culprit). Answer **y** to re-enter, or **n** to run the keystore script yourself after the install. |
| *"That does not look like a Postgres/Oracle repository location"* | Use `<host>:<port>/<database>` for Postgres or `jdbc:oracle:thin:@<host>:<port>/<service>` for Oracle, or press Enter to skip and configure the repository after the install. |
| *"Not found in \<folder\>: sksKey.pwd, …"* (joining a cluster) | The folder must hold all three files from the first server's `striim\conf`. A network path needs admin rights on that server. |
| *"Striim X is below 5.0"* | This wizard is 5.x-only. Use the legacy `msjetchecker.ps1` for 4.x. |
| *"Striim X is an early-5.0.x build from the Java 11 era"* | This wizard supports only the Java-17 line (~5.0.6+). Prefer upgrading Striim; you can confirm to continue anyway. |
| *"Cannot reach \<server\> on auth port 908x"* (Agent) | The agent machine can't reach the Striim server right now. You can continue installing, but the agent won't connect until it's fixed — see [Network requirements](#network-requirements). Also check VPN status and that the server node is up. |
| Drive warning: under 500 MB or under 10% free | Pick a different drive from the table, or clear space. Striim should never run on a drive below 10% free. |
| *"MEM_MIN (...) must be <= MEM_MAX (...)"* | In the settings update flow, the min heap can't exceed the max heap. Re-enter both. |

### Execution failures

When a step fails you'll see `[R]etry / [S]kip / [A]bort` (or `[R]etry / [A]bort` for a critical step) plus the transcript path. **Retry first** — transient network and installer issues are common and every step is safe to retry.

| Symptom | Fix |
|---|---|
| *"Another MSI installation is already in progress"* (exit code 1618) | Windows Update or another installer holds the MSI mutex. Wait for it to finish (check for `msiexec` activity), then choose **Retry**. |
| *"Success — reboot required"* (exit code 3010) | Not a failure. The install continues; reboot the machine once the wizard finishes. |
| *"A newer version of this runtime is already installed"* (exit code 5100) | A VC++ 2015-2022 runtime is present. MSJet needs the 2015-2019 line — uninstall *Microsoft Visual C++ 2015-2022 Redistributable (x64)* via **Settings → Apps**, then choose **Retry**. |
| A download keeps failing | Check proxy/firewall rules for the hosts in [Network requirements](#network-requirements). Partially-downloaded files resume on Retry. As a last resort, build a bundle on another machine with [`-DownloadOnly`](#offline--air-gapped-installs) and copy `downloads\` over. |
| Offline install tries to download (`cached: no`, *"…it must already be at \<path\>"*) | The bundle isn't where the wizard looks. Keep `downloads\` beside the script in a writable folder (not `C:\Windows\System32` or `Program Files`), and check the version and profile match the bundle. |
| OJet source fails with *"ocijdbc21.dll: Can't find dependent libraries"* | The Instant Client folder isn't on the machine PATH, or `NATIVE_LIBS` points at the wrong folder. Run maintenance **[2] Add/refresh JDBC drivers** and select *Oracle Instant Client*; it fixes both and restarts the service. |
| *"PATH resolves java to \<not 17\>"* warning | Another Java (8/11) sits earlier on the PATH. The agent uses whatever `java` resolves first. Reorder the machine PATH so JDK 17 wins, or ensure `JAVA_HOME` points at the JDK 17 directory. The warning names the exact offending Java and its location. |
| Keystore step fails | The error quotes the script's own message, e.g. *"Keystore script reported a failure: 'Unsupported MDR type: "…'"*. Any partial keystore from that attempt is removed, so Retry starts clean. The keystore scripts need the cluster `sys` password (Node: also `admin`, the MDR type and the MDR password) and, for an Agent, a reachable cluster. |
| Checksum mismatch on a cached or downloaded file | A cached file that fails its SHA-256 is re-downloaded automatically. A freshly downloaded mismatch prompts: *"Checksum mismatch - keep the file anyway? (y/N)"* — answer no to discard and retry. |
| Elevated window closed / machine rebooted mid-install | Run the script again. Detection finds the partial install, and every step skips what's already done — the wizard picks up where it left off (a partially-extracted directory may need maintenance **[5] Clean reinstall**). |

### After the install

| Symptom | Fix |
|---|---|
| Agent doesn't appear under **Monitor → Agents** in the Striim console | 1) `Get-Service 'Striim Agent'` — is it Running? Start it if not. 2) Check `<install>\logs\` for connection errors. 3) Confirm cluster name and server address: maintenance **[3] Update Striim settings**. 4) Confirm the keystore/`sys` password were correct. 5) Re-check firewall ports (the verify report includes a live reachability check). |
| Service won't start | Check `<install>\logs\` for the agent's own error. Common causes: wrong cluster credentials, an over-large `MEM_MAX` for the machine's RAM, the cluster being down, or an older install whose Windows service `ImagePath` starts with a bare `java.exe` (Windows services only see the system `PATH` from the last boot, so they can fail right after Java 17 is installed or pick up an older Java). **Automatic fix:** run an upgrade or reinstall with the current `Install-Striim.ps1`. **Manual remedy for an older install:** inspect `(Get-CimInstance Win32_Service -Filter "DisplayName='Striim Agent'").PathName` (or under `HKLM:\SYSTEM\CurrentControlSet\Services\<service>` — for a Node, check both `com.webaction.runtime.Server` and `Derby`) and replace only the leading bare `java.exe` with the **double-quoted** full path to Java 17's `java.exe` (for example `"C:\Program Files\Microsoft\jdk-17.0.21.21-hotspot\bin\java.exe" -classpath ...`), keeping everything after it unchanged. Update `wrapper.java.command` in `wrapper.conf` as well if you ever re-run `installService.bat` manually. |
| New JDBC driver not being used | Drivers only load at service start. Maintenance **[2] Add/refresh JDBC drivers** restarts the service for you; if you copied a jar in manually, restart the service yourself: `Restart-Service 'Striim Agent'`. |
| Verify shows a red `[FAIL]` line | Each verify line maps to one requirement. Re-run the wizard — the install flow only acts on what's missing, so it functions as a targeted repair. |
| OLE DB driver version warning | An OLE DB Driver for SQL Server is installed but isn't a version this wizard has validated (`18.2.3.0`, `18.7.4.0`). It usually works; if you see MSJet connection issues, contact Striim support with the transcript. |
| Heap/cluster settings aren't taking effect | The service `wrapper.conf` overrides `agent.conf` at JVM start. Use maintenance **[3] Update Striim settings**, which rewrites both files in lockstep. |
| A custom JVM option disappeared after an upgrade | Check the upgrade transcript for *"Copied N custom JVM option(s)"* and for a warning that the new version sets an option to a different value (the new value is kept). The old file is in `<drive>:\striim_backups\upgrade_*\conf\…\wrapper.conf`. Upgrades by older versions of this wizard did not copy them. |
| Node with an Oracle/PostgreSQL repository won't start | The repository tables must exist: run `DefineMetadataRepos<Type>.sql` and `DefineMeteringRepos<Type>.sql` from `<install>\conf` on the database. Check the repository port is open (the verify report includes a live check). |
| A newly joined server doesn't appear in the cluster | 1) With TCP/IP discovery, `ServerNodeAddress` must be identical on every server — set the line from the summary on each existing server and restart them. 2) Open TCP `5701` between all servers. 3) All servers must run the same Striim version, with synced clocks and a non-trial licence. |

### Still stuck?

Send Striim support the install transcript (`<install>\logs\install-*.log`). It contains the full step-by-step record of what happened — that single file answers most questions.

---

## Security notes

- **Passwords are never written to disk in plaintext.** Keystore, `sys`, and (for a Node) `admin` and MDR passwords are collected as masked secure input. When the wizard hands off to its elevated process, they're encrypted with Windows DPAPI under your user account — the plan file is useless to any other user or machine — and the file is deleted as soon as execution completes. If any password contains characters outside the command-line-safe allowlist (letters, digits, and `@#$*_+-[]{}:./?~`), the wizard does not pass it through `cmd.exe` and defers keystore generation to interactive entry.
- **Transcripts never contain passwords.** The wizard echoes the plan into the transcript (mode, version, path, cluster, server, service, drivers) but excludes secrets by construction. Deferral reasons name which password, never its characters. JVM options carried forward on upgrade are logged by name only.
- **Joining a cluster copies secrets.** `sks.p12` and `sksKey.pwd` unlock the cluster's keystore. The wizard stages them in its working folder only until they're copied into `conf\`, then deletes its copies; delete any copies you made yourself.
- **Your own `startUp.properties` contains your licence keys.** Don't commit it to a repository or share it in screenshots.
- **One elevation, reviewed first.** Nothing on the machine changes until you've approved the plan card, and admin rights are requested exactly once per flow.
- **Checksums.** Offline bundles ship with SHA-256 hashes in `manifest.json`; cached files with known hashes are re-verified before use.
- **No invasive system queries.** Prerequisite detection reads the registry directly; the wizard never queries `Win32_Product` (which is slow and can trigger MSI repair side effects on unrelated software).

---

## FAQ

**Is it safe to re-run?**
Yes — that's the design. Every step checks before it acts, so re-running skips everything already done. Re-running is also the repair procedure.

**Can I run it on a machine that already has Java 8 or 11?**
Yes. The wizard installs Java 17 alongside and warns you precisely if the older Java would still win on the PATH, including what to change.

**Does approving the plan install things I already have?**
No. Present components get "present" / "verify only" entries on the plan card; only missing items are downloaded and installed.

**How do I change the cluster or server address later?**
Maintenance menu **[3] Update Striim settings** — it rewrites both `agent.conf` and the service `wrapper.conf` and restarts the service.

**How do I add a JDBC driver later?**
Maintenance menu **[2] Add/refresh JDBC drivers**.

**How do I start, stop, or restart the service?**
Maintenance menu **[4] Manage service**, or directly with `Start-Service 'Striim Agent'` / `Stop-Service 'Striim Agent'` / `Restart-Service 'Striim Agent'`.

**Where does the wizard put its own files?**
Downloads in `downloads\` next to the script, transcripts in `<install>\logs\`, and a copy of the script itself in the install directory for future maintenance runs.

**How do I upgrade Striim?**
Re-run the wizard on the machine and choose **[6] Upgrade version** from the maintenance menu. It reads your current settings first, backs up your config/keystore/jars and `wrapper.conf`, swaps the install for the new version, and restores everything — including custom JVM options — with one UAC prompt and no retyped settings.

**How do I add a second server to a Node cluster?**
On the new machine, run the wizard and pick **[3] Node - Join an existing cluster**, with `sks.p12`, `sksKey.pwd` and `startUp.properties` from the first server's `striim\conf` to hand. See [Joining an existing cluster](#joining-an-existing-cluster).

**Can a joining server be set up by typing the passwords instead of copying the keystore?**
Not with this wizard. Striim's documented procedure copies the first server's keystore, and generating a new keystore with the same passwords is untested.

**Can a Node use Oracle or PostgreSQL instead of Derby?**
Yes — pick it at the metadata repository question. Create the repository tables first with Striim's `Define*Repos*.sql` scripts. See [Metadata repository (Node)](#metadata-repository-node).

**How do I tell which version of the installer someone ran?**
The banner and the first lines of the transcript show `Installer v<version> (sha256 <hash>)`. Compare the hash with `Get-FileHash Install-Striim.ps1` (first 12 characters, lowercase).

**Does uninstall remove Java / VC++ / OLE DB?**
No — those are shared components other software may rely on. The uninstall summary prints one-line manual removal instructions for each if you want them gone.
