param(
    [switch]$Execute,
    [string]$TestWorkdir = (Join-Path $HOME 'Desktop\ASCYN-PRO-TEST')
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repoRoot = Split-Path -Parent $PSScriptRoot
$testRoot = (Resolve-Path -LiteralPath $TestWorkdir).Path
$container = 'supabase_db_ASCYN-PRO-TEST'
$network = 'ascyn-test-secure'

Set-Location $repoRoot

function Assert-TestTarget {
    $configPath = Join-Path $testRoot 'supabase\config.toml'

    if (-not (Test-Path $configPath)) {
        throw 'Test configuration not found.'
    }

    $config = Get-Content $configPath -Raw

    $requiredPatterns = @(
        '(?m)^project_id\s*=\s*"ASCYN-PRO-TEST"\s*$',
        '(?m)^port\s*=\s*55321\s*$',
        '(?m)^port\s*=\s*55322\s*$',
        '(?m)^port\s*=\s*55324\s*$',
        '(?m)^site_url\s*=\s*"http://127\.0\.0\.1:3001"\s*$'
    )

    foreach ($pattern in $requiredPatterns) {
        if ($config -notmatch $pattern) {
            throw 'Unexpected test configuration.'
        }
    }

    $raw = docker inspect $container

    if ($LASTEXITCODE -ne 0) {
        throw 'Test container inspection failed.'
    }

    $info = ($raw | ConvertFrom-Json)[0]

    if ($info.Name -ne "/$container") {
        throw 'Unexpected container identity.'
    }

    if (-not $info.State.Running) {
        throw 'Test database is not running.'
    }

    $volumes = @($info.Mounts | Where-Object {
        $_.Destination -eq '/var/lib/postgresql/data'
    })

    if ($volumes.Count -ne 1 -or
        $volumes[0].Name -ne $container) {
        throw 'Unexpected database storage volume.'
    }

    $networks = @(
        $info.NetworkSettings.Networks.PSObject.Properties.Name
    )

    if ($networks.Count -ne 1 -or
        $networks[0] -ne $network) {
        throw 'Unexpected Docker network.'
    }

    $bindings = @(
        $info.NetworkSettings.Ports.'5432/tcp'
    )

    if ($bindings.Count -eq 0) {
        throw 'Database port binding missing.'
    }

    foreach ($binding in $bindings) {
        if ($binding.HostPort -ne '55322' -or
            $binding.HostIp -notin @('127.0.0.1', '::1')) {
            throw 'Unsafe database port binding.'
        }
    }

    $services = @{
        'supabase_kong_ASCYN-PRO-TEST' = @{
            Internal = '8000/tcp'
            External = '55321'
        }
        'supabase_inbucket_ASCYN-PRO-TEST' = @{
            Internal = '8025/tcp'
            External = '55324'
        }
    }

    foreach ($name in $services.Keys) {
        $serviceRaw = docker inspect $name

        if ($LASTEXITCODE -ne 0) {
            throw "Service inspection failed: $name"
        }

        $service = ($serviceRaw | ConvertFrom-Json)[0]

        if (-not $service.State.Running) {
            throw "Service not running: $name"
        }

        $serviceNetworks = @(
            $service.NetworkSettings.Networks.PSObject.Properties.Name
        )

        if ($serviceNetworks.Count -ne 1 -or
            $serviceNetworks[0] -ne $network) {
            throw "Unexpected service network: $name"
        }

        $internal = $services[$name].Internal
        $external = $services[$name].External

        $portProperty = $service.NetworkSettings.Ports.PSObject.Properties[$internal]

        if ($null -eq $portProperty -or
            $null -eq $portProperty.Value) {
            throw "Missing service binding: $name"
        }

        foreach ($binding in @($portProperty.Value)) {
            if ($binding.HostPort -ne $external -or
                $binding.HostIp -notin @('127.0.0.1', '::1')) {
                throw "Unsafe service binding: $name"
            }
        }
    }

    Write-Host '[PASS] Disposable database identity verified.' -ForegroundColor Green
}

function Assert-TestEnvironment {
    $check = @'
const fs = require('fs');
const dotenv = require('dotenv');
const e = dotenv.parse(fs.readFileSync('.env.test.local'));

const expected = {
    NEXT_PUBLIC_SUPABASE_URL: 'http://127.0.0.1:55321',
    NEXT_PUBLIC_SITE_URL: 'http://127.0.0.1:3001',
    TEST_MAILPIT_URL: 'http://127.0.0.1:55324',
    ASCYN_TEST_ENVIRONMENT: 'true'
};

for (const [key, value] of Object.entries(expected)) {
    if (e[key] !== value) {
        throw new Error('Invalid test setting: ' + key);
    }
}

const db = new URL(e.TEST_DATABASE_URL);

if (!['postgres:', 'postgresql:'].includes(db.protocol) ||
    db.hostname !== '127.0.0.1' ||
    db.port !== '55322' ||
    db.pathname !== '/postgres' ||
    db.search ||
    db.hash ||
    !db.username ||
    !db.password) {
    throw new Error('Unexpected database connection target.');
}

if (!e.NEXT_PUBLIC_SUPABASE_ANON_KEY?.startsWith('sb_publishable_') ||
    !e.SUPABASE_SERVICE_ROLE_KEY?.startsWith('sb_secret_')) {
    throw new Error('Unexpected API credential format.');
}

for (const key of Object.keys(e)) {
    if (process.env[key] !== undefined &&
        process.env[key] !== e[key]) {
        throw new Error('Inherited environment conflict: ' + key);
    }
}

console.log('[PASS] Test environment configuration verified.');
'@

    node -e $check

    if ($LASTEXITCODE -ne 0) {
        throw 'Test environment verification failed.'
    }
}

function Assert-FileSynchronization {
    $sourcePath = Join-Path $repoRoot 'supabase\migrations'
    $targetPath = Join-Path $testRoot 'supabase\migrations'

    $source = @(
        Get-ChildItem $sourcePath -File -Recurse |
        ForEach-Object {
            $relative = $_.FullName.Substring($sourcePath.Length + 1)
            "${relative}:$((Get-FileHash $_.FullName).Hash)"
        }
    )

    $target = @(
        Get-ChildItem $targetPath -File -Recurse |
        ForEach-Object {
            $relative = $_.FullName.Substring($targetPath.Length + 1)
            "${relative}:$((Get-FileHash $_.FullName).Hash)"
        }
    )

    if ($source.Count -eq 0 -or $target.Count -eq 0) {
        throw 'Migration files missing.'
    }

    $differences = @(Compare-Object $source $target)

    if ($differences.Count -gt 0) {
        throw 'Migration synchronization failed.'
    }

    foreach ($file in @('seed.sql', 'seed-test-actors.sql')) {
        $a = (Get-FileHash (Join-Path $repoRoot "supabase\$file")).Hash
        $b = (Get-FileHash (Join-Path $testRoot "supabase\$file")).Hash

        if ($a -ne $b) {
            throw "Seed synchronization failed: $file"
        }
    }

    Write-Host '[PASS] Migration and seed synchronization verified.' -ForegroundColor Green
}

function Wait-TestAuth {
    $probe = @"
const fs = require('fs');
const dotenv = require('dotenv');
const e = dotenv.parse(fs.readFileSync('.env.test.local'));
if (e.NEXT_PUBLIC_SUPABASE_URL !== 'http://127.0.0.1:55321') process.exit(1);
fetch('http://127.0.0.1:55321/auth/v1/health', {
    headers: { apikey: e.NEXT_PUBLIC_SUPABASE_ANON_KEY },
    signal: AbortSignal.timeout(2000)
}).then(r => { if (!r.ok) process.exitCode = 1; }).catch(() => { process.exitCode = 1; });
"@

    foreach ($attempt in 1..3) {
        node -e $probe
        if ($LASTEXITCODE -eq 0) { return }
        Start-Sleep -Seconds 1
    }

    # A local auth container can get a new address during reset.
    # Restart only the previously verified disposable gateway to refresh DNS.
    Assert-TestTarget
    $null = docker restart 'supabase_kong_ASCYN-PRO-TEST'
    if ($LASTEXITCODE -ne 0) { throw 'Disposable gateway restart failed.' }

    foreach ($attempt in 1..12) {
        node -e $probe
        if ($LASTEXITCODE -eq 0) { return }
        Start-Sleep -Seconds 1
    }

    throw 'Disposable auth service did not become ready.'
}

function Reset-TestDatabase {
    Assert-TestTarget
    Assert-TestEnvironment
    Assert-FileSynchronization

    Write-Host '[RESET] Rebuilding disposable test database...' -ForegroundColor Yellow

    npx --yes supabase@2.109.1 db reset --local --workdir $testRoot --network-id $network

    if ($LASTEXITCODE -ne 0) {
        throw 'Disposable database reset failed.'
    }

    Assert-TestTarget
    Wait-TestAuth

    $sql = "SELECT CASE WHEN (SELECT COUNT(*) FROM auth.users) = 0 AND (SELECT COUNT(*) FROM public.quiz_attempts) = 0 AND (SELECT COUNT(*) FROM public.remediation_cycles) = 0 AND (SELECT COUNT(*) FROM public.student_progress) = 0 AND (SELECT COUNT(*) FROM public.schools WHERE slug IN ('test-academy-alpha','test-academy-beta')) = 2 THEN 'CLEAN' ELSE 'INVALID' END;"

    $result = docker exec $container psql -U postgres -d postgres -v ON_ERROR_STOP=1 -tAc $sql

    if ($LASTEXITCODE -ne 0 -or
        ($result -join '').Trim() -ne 'CLEAN') {
        throw 'Database baseline verification failed.'
    }

    Write-Host '[PASS] Clean database baseline verified.' -ForegroundColor Green
}

Assert-TestTarget
Assert-TestEnvironment
Assert-FileSynchronization

$suites = @(
    Get-ChildItem (Join-Path $repoRoot 'tests\integration') -Recurse -File -Filter '*.test.ts' |
    Sort-Object FullName
)

if ($suites.Count -eq 0) {
    throw 'No integration test suites discovered.'
}

Write-Host "[PASS] Discovered $($suites.Count) integration test suites." -ForegroundColor Green

if (-not $Execute) {
    Write-Host '[SAFE] Verification only. No reset performed.' -ForegroundColor Green
    exit 0
}

$results = @()
$completed = 0
$previousRunnerMode = $env:ASCYN_DISPOSABLE_RUNNER

$env:ASCYN_DISPOSABLE_RUNNER = 'true'

try {
    foreach ($suite in $suites) {
        $relative = $suite.FullName.Substring($repoRoot.Length + 1)
        $relative = $relative.Replace('\', '/')
        $number = $completed + 1

        Write-Host ""
        Write-Host "========================================" -ForegroundColor Cyan
        Write-Host "[SUITE $number/$($suites.Count)] $relative" -ForegroundColor Cyan
        Write-Host "========================================" -ForegroundColor Cyan

        Reset-TestDatabase

        Assert-TestTarget
        Assert-TestEnvironment
        Assert-FileSynchronization

        $timer = [System.Diagnostics.Stopwatch]::StartNew()

        npx --no-install vitest run --config vitest.integration.config.ts $relative

        $testExitCode = $LASTEXITCODE
        $timer.Stop()

        $completed++

        $status = if ($testExitCode -eq 0) {
            'PASS'
        } else {
            'FAIL'
        }

        $results += [PSCustomObject]@{
            Suite = $relative
            Status = $status
            ExitCode = $testExitCode
            Seconds = [math]::Round($timer.Elapsed.TotalSeconds, 2)
        }

        if ($testExitCode -eq 0) {
            Write-Host "[PASS] $relative" -ForegroundColor Green
        } else {
            Write-Host "[FAIL] $relative" -ForegroundColor Red
            Write-Host '[STOP] Failed suite evidence retained for investigation.' -ForegroundColor Yellow
            break
        }

        $percent = [math]::Round(
            ($completed / $suites.Count) * 100, 1
        )

        Write-Host "[PROGRESS] $completed/$($suites.Count) suites ($percent%)" -ForegroundColor Cyan
    }

    $passed = @($results | Where-Object { $_.Status -eq 'PASS' }).Count
    $failed = @($results | Where-Object { $_.Status -eq 'FAIL' }).Count
    $remaining = $suites.Count - $completed

    Write-Host ""
    Write-Host '========== INTEGRATION SUMMARY ==========' -ForegroundColor Cyan

    $results | Format-Table -AutoSize

    Write-Host "Total suites: $($suites.Count)"
    Write-Host "Executed: $completed"
    Write-Host "Passed: $passed"
    Write-Host "Failed: $failed"
    Write-Host "Not executed: $remaining"

    if ($failed -gt 0 -or $remaining -gt 0) {
        throw 'Integration validation incomplete. Review failed suite.'
    }

    Reset-TestDatabase

    Write-Host '[PASS] All discovered integration suites passed.' -ForegroundColor Green
    Write-Host '[PASS] Final clean database baseline verified.' -ForegroundColor Green
}
finally {
    if ($null -eq $previousRunnerMode) {
        Remove-Item Env:ASCYN_DISPOSABLE_RUNNER -ErrorAction SilentlyContinue
    } else {
        $env:ASCYN_DISPOSABLE_RUNNER = $previousRunnerMode
    }
}
