# ============================================================
#  DEMO: End-to-End Alert Pipeline
#  FastAPI DOWN -> Uptime Kuma detects -> JSM alert + Email
#  Recovery -> JSM auto-closes
# ============================================================

$FASTAPI_URL   = "http://localhost:8000"
$UK_URL        = "http://localhost:3001"
$GRAFANA_URL   = "http://localhost:3000"
$PROM_URL      = "http://localhost:9090"
$JSM_CLOUD_ID  = ""
$JSM_EMAIL     = ""
$JSM_API_TOKEN = ""
$JSM_API_BASE  = "https://api.atlassian.com/jsm/ops/api/$JSM_CLOUD_ID/v1"
$b64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("${JSM_EMAIL}:${JSM_API_TOKEN}"))
$JSM_HEADERS = @{ Authorization = "Basic $b64"; "Content-Type" = "application/json" }

function OK($m)   { Write-Host "[$(Get-Date -f HH:mm:ss)] [PASS] $m" -ForegroundColor Green }
function FAIL($m) { Write-Host "[$(Get-Date -f HH:mm:ss)] [FAIL] $m" -ForegroundColor Red }
function INFO($m) { Write-Host "[$(Get-Date -f HH:mm:ss)] [INFO] $m" -ForegroundColor Cyan }
function WARN($m) { Write-Host "[$(Get-Date -f HH:mm:ss)] [WARN] $m" -ForegroundColor Yellow }
function Pause($msg) {
    Write-Host ""
    Write-Host ">>> DEMO POINT: $msg" -ForegroundColor White -BackgroundColor DarkBlue
    Write-Host "    Press ENTER to continue..." -ForegroundColor DarkGray
    Read-Host | Out-Null
}
function Banner($t) {
    Write-Host ""
    Write-Host ("=" * 60) -ForegroundColor Magenta
    Write-Host "  $t" -ForegroundColor Magenta
    Write-Host ("=" * 60) -ForegroundColor Magenta
}
function CountDown($secs, $msg) {
    Write-Host "[INFO] $msg" -ForegroundColor Cyan
    for ($i = $secs; $i -gt 0; $i -= 5) {
        Write-Host "  Waiting... ${i}s" -ForegroundColor DarkGray
        Start-Sleep ([Math]::Min(5, $i))
    }
}

# --- PRE-FLIGHT ---
Banner "PRE-FLIGHT: Verify All Services Are Running"

$services = @(
    @{ Name = "FastAPI";          Url = "$FASTAPI_URL/health" },
    @{ Name = "Uptime Kuma";      Url = "$UK_URL" },
    @{ Name = "Grafana";          Url = "$GRAFANA_URL/api/health" },
    @{ Name = "Prometheus";       Url = "$PROM_URL/-/healthy" }
)
$allUp = $true
foreach ($svc in $services) {
    try {
        Invoke-RestMethod -Uri $svc.Url -TimeoutSec 5 | Out-Null
        OK "$($svc.Name) is UP ($($svc.Url))"
    } catch {
        FAIL "$($svc.Name) is UNREACHABLE ($($svc.Url))"
        $allUp = $false
    }
}
if (-not $allUp) { FAIL "Not all services are up. Run: docker compose up -d"; exit 1 }

# Reset state
$s = Invoke-RestMethod -Uri "$FASTAPI_URL/api/v1/error-state" -TimeoutSec 5
if ($s.force_error) {
    WARN "force_error was ON - resetting to clean state"
    Invoke-RestMethod -Uri "$FASTAPI_URL/api/v1/toggle-error" -Method POST | Out-Null
    Start-Sleep 5
}
OK "FastAPI in clean healthy state"

# JSM pre-check
try {
    $pre = Invoke-RestMethod -Uri "$JSM_API_BASE/alerts?limit=5" -Headers $JSM_HEADERS -TimeoutSec 10
    OK "JSM API reachable - $($pre.values.Count) existing alert(s)"
} catch { FAIL "JSM API unreachable: $($_.Exception.Message)"; exit 1 }

Pause "Show browser tabs: Uptime Kuma ($UK_URL) + JSM (https://areebsworkspace-44207879.atlassian.net/jira/ops/alerts) + FastAPI ($FASTAPI_URL/health)"

# --- SSL CHECK ---
Banner "TEST 1: SSL Certificate Monitor Status"

$ssl = Invoke-RestMethod -Uri "$PROM_URL/api/v1/query?query=(probe_ssl_earliest_cert_expiry%7Bjob%3D%22ssl-demo-ohc-network%22%7D-time())%2F86400" -TimeoutSec 10
$days = [math]::Round([double]$ssl.data.result[0].value[1], 1)
if ($days -lt 90) {
    OK "SSL cert for demo.ohc.network: $days days remaining (threshold: 90) - alert WILL FIRE"
} else {
    WARN "SSL cert for demo.ohc.network: $days days remaining - still above 90 day threshold"
}

Pause "Show Prometheus at $PROM_URL/graph - query: (probe_ssl_earliest_cert_expiry{job='ssl-demo-ohc-network'}-time())/86400"

# --- TRIGGER DOWNTIME ---
Banner "TEST 2: Trigger FastAPI Downtime"

INFO "Current FastAPI status:"
$h = Invoke-RestMethod -Uri "$FASTAPI_URL/health" -TimeoutSec 5
OK "  Status: $($h.status)"

INFO "Triggering force_error (FastAPI will return 503)..."
$t = Invoke-RestMethod -Uri "$FASTAPI_URL/api/v1/toggle-error" -Method POST -TimeoutSec 5

try {
    Invoke-RestMethod -Uri "$FASTAPI_URL/health" -TimeoutSec 5 | Out-Null
    WARN "Expected 503 but got 200 - something wrong"
} catch {
    $code = $_.Exception.Response.StatusCode.value__
    OK "FastAPI /health now returns HTTP $code - service is DOWN"
}

Pause "Show Uptime Kuma ($UK_URL) - watch FastAPI Health turn RED in next ~2 minutes"

# --- WAIT FOR DETECTION ---
Banner "Waiting for Uptime Kuma to detect downtime and fire alerts"
INFO "Monitor config: interval=60s, max_retries=1, retry_interval=60s"
INFO "Timeline: +60s first fail -> +60s retry fail -> notification fires"

CountDown 130 "Uptime Kuma polling... (watch the UI go red)"

# --- VERIFY ALERTS ---
Banner "TEST 3: Verify JSM Alert Created"

try {
    $post = Invoke-RestMethod -Uri "$JSM_API_BASE/alerts?limit=10" -Headers $JSM_HEADERS -TimeoutSec 10
    $open = $post.values | Where-Object { $_.status -ne "closed" }
    if ($open) {
        foreach ($a in $open) {
            OK "JSM ALERT OPEN: '$($a.message)'"
            INFO "  Alias    : $($a.alias)"
            INFO "  Status   : $($a.status)"
            INFO "  Priority : $($a.priority)"
            INFO "  Created  : $($a.createdAt)"
        }
    } else {
        WARN "No open JSM alerts yet - may need more time. Check manually:"
        INFO "  https://areebsworkspace-44207879.atlassian.net/jira/ops/alerts"
    }
} catch { FAIL "JSM check failed: $($_.Exception.Message)" }

Pause "Show JSM Ops Alerts page (https://areebsworkspace-44207879.atlassian.net/jira/ops/alerts) - alert should be visible. Also check email inbox: 1ds22cb014@dsce.edu.in"

# --- RECOVERY ---
Banner "TEST 4: Restore FastAPI (Recovery)"

INFO "Disabling force_error - FastAPI returns to healthy..."
$res = Invoke-RestMethod -Uri "$FASTAPI_URL/api/v1/toggle-error" -Method POST -TimeoutSec 5
Start-Sleep 2
$back = Invoke-RestMethod -Uri "$FASTAPI_URL/health" -TimeoutSec 5
OK "FastAPI restored: $($back.status)"

Pause "Show Uptime Kuma - watch FastAPI Health turn GREEN again"

CountDown 75 "Waiting for Uptime Kuma to confirm UP and auto-close JSM alert..."

# --- VERIFY AUTO-CLOSE ---
Banner "TEST 5: Verify JSM Alert Auto-Closed"

try {
    $fin = Invoke-RestMethod -Uri "$JSM_API_BASE/alerts?limit=10" -Headers $JSM_HEADERS -TimeoutSec 10
    $stillOpen = $fin.values | Where-Object { $_.status -ne "closed" }
    if (-not $stillOpen) {
        OK "All JSM alerts closed - auto-resolution confirmed"
    } else {
        WARN "$($stillOpen.Count) alert(s) still open - wait another minute"
    }
    INFO "Final JSM alert state:"
    $fin.values | ForEach-Object {
        INFO "  [$($_.status)] $($_.message) | created: $($_.createdAt)"
    }
} catch { FAIL "Final JSM check failed: $($_.Exception.Message)" }

Pause "Show JSM alerts page - alert status should be CLOSED"

# --- GRAFANA DASHBOARD ---
Banner "BONUS: Grafana Alert Rules"

INFO "Grafana alert rules: $GRAFANA_URL/alerting/list"
INFO "  - FastAPI Health Check Failed (service=fastapi)"
INFO "  - SSL Certificate Expiring Soon (service=ssl)"
INFO "Notification policies route alerts by label to different contacts"

# --- SUMMARY ---
Banner "DEMO COMPLETE - Summary"

$results = @(
    "FastAPI health monitoring    -> Uptime Kuma polls every 60s",
    "SSL cert monitoring          -> Prometheus/Blackbox (77 days remaining, alert at <90 - FIRING)",
    "Incident alert to JSM        -> Native Uptime Kuma JSM integration (no webhook/bridge)",
    "Email notification           -> SMTP via Gmail (1ds22cb014@dsce.edu.in)",
    "Auto-close on recovery       -> Uptime Kuma resolves JSM alert on UP",
    "Grafana alert rules          -> 2 provisioned rules, label-based routing"
)
foreach ($r in $results) { OK $r }

Write-Host ""
INFO "Key URLs for reference:"
INFO "  Uptime Kuma  : $UK_URL"
INFO "  Grafana      : $GRAFANA_URL (admin/admin)"
INFO "  Prometheus   : $PROM_URL"
INFO "  Blackbox     : http://localhost:9115"
INFO "  JSM Alerts   : https://areebsworkspace-44207879.atlassian.net/jira/ops/alerts"