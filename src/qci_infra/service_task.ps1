# READ-ONLY probe for a "windows-task" service check (qci-infra service-check), run via Run Command.
# The caller prepends a `$cfg = ... | ConvertFrom-Json` line with the service settings (see services.py).
# Reports the Windows scheduled tasks whose action matches $cfg.task (minus $cfg.task_exclude) and the
# newest run found in the service's log files: lines are grouped by the `run` group of $cfg.line, a run
# counts only if one of its lines matches $cfg.run_match. Prints one JSON line, kept under the ~4 KB
# Run Command output limit (at most 5 fail, 8 report and 3 last lines). Changes nothing.
$ErrorActionPreference = 'Stop'
$out = [ordered]@{ host = $env:COMPUTERNAME; tz = [TimeZoneInfo]::Local.Id; tasks = @(); logs = @(); run = $null; gaps = @() }
function Utc($d) { if ($d -and $d.Year -gt 2000) { $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } else { $null } }
function Cut($s, $n = 200) { if ($s.Length -gt $n) { $s.Substring(0, $n) } else { $s } }

try {
  foreach ($t in Get-ScheduledTask) {
    $acts = @($t.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)".Trim() })
    $text = $acts -join ' ; '
    if ($text -notmatch $cfg.task -or ($cfg.task_exclude -and $text -match $cfg.task_exclude)) { continue }
    $i = $t | Get-ScheduledTaskInfo
    $out.tasks += [ordered]@{ n = "$($t.TaskPath)$($t.TaskName)"; s = "$($t.State)"; lr = Utc $i.LastRunTime
                              r = [int64]$i.LastTaskResult; nr = Utc $i.NextRunTime; a = Cut $text 300 }
  }
} catch { $out.gaps += "scheduled tasks: $(Cut $_.Exception.Message)" }

try {
  # skip patterns on drives this server lacks (Get-ChildItem fails on a missing drive)
  $files = @($cfg.logs | Where-Object { Test-Path (Split-Path -Qualifier $_) } |
             ForEach-Object { Get-ChildItem -Path $_ -ErrorAction SilentlyContinue } | Where-Object { -not $_.PSIsContainer } |
             Sort-Object LastWriteTime -Descending | Select-Object -First ([int]$cfg.max_files))
  $out.logs = @($files | ForEach-Object { "$($_.FullName) $(Utc $_.LastWriteTime)" })
  $line = [regex]$cfg.line
  foreach ($f in $files) {
    # the service may be writing the file: open it with FileShare.ReadWrite
    $fs = [IO.File]::Open($f.FullName, 'Open', 'Read', 'ReadWrite')
    try { $rd = New-Object IO.StreamReader($fs); $all = $rd.ReadToEnd() -split "`r?`n" } finally { $fs.Dispose() }
    $runs = [ordered]@{}; $cur = $null
    foreach ($l in $all) {
      if (-not $l) { continue }
      $m = $line.Match($l)
      if ($m.Success) {
        $id = $m.Groups['run'].Value; $text = "$($m.Groups['level'].Value):$($m.Groups['msg'].Value)"
        if (-not $runs.Contains($id)) { $runs[$id] = [ordered]@{ id = $id; start = $m.Groups['ts'].Value; end = $null; n = 0; lv = @{}
                                                                 hit = $false; done = $false; fail = @(); rep = @(); last = @() } }
        $cur = $runs[$id]; $cur.end = $m.Groups['ts'].Value; $lvl = $m.Groups['level'].Value
        $cur.lv[$lvl] = 1 + [int]$cur.lv[$lvl]
      } elseif ($cur) { $text = ":$l" } else { continue }  # continuation line (e.g. a traceback)
      $cur.n++
      if (-not $cur.hit -and $text -match $cfg.run_match) { $cur.hit = $true }
      if ($text -match $cfg.done) { $cur.done = $true }
      if ($cur.fail.Count -lt 5 -and @($cfg.fail | Where-Object { $text -match $_ }).Count) { $cur.fail += Cut $text 150 }
      if ($cur.rep.Count -lt 8 -and @($cfg.report | Where-Object { $text -match $_ }).Count) { $cur.rep += Cut $text 150 }
      $cur.last = @($cur.last + (Cut $text 160) | Select-Object -Last 3)
    }
    $hit = @($runs.Values | Where-Object { $_.hit } | Sort-Object { $_.start } | Select-Object -Last 1)
    if ($hit.Count) {
      $r = $hit[0]; $fmt = [Globalization.CultureInfo]::InvariantCulture
      $out.run = [ordered]@{ file = $f.Name; id = $r.id; n = $r.n; lv = $r.lv; done = $r.done; fail = $r.fail; rep = $r.rep
                             last = $r.last; start = Utc ([datetime]::ParseExact($r.start, $cfg.ts_format, $fmt))
                             end = Utc ([datetime]::ParseExact($r.end, $cfg.ts_format, $fmt)) }
      break
    }
  }
} catch { $out.gaps += "logs: $(Cut $_.Exception.Message)" }
$out | ConvertTo-Json -Compress -Depth 5
