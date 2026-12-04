#requires -Version 7
<#
.SYNOPSIS
  Repeatable Windows x64 build of mono-2.0-bdwgc.dll (Boehm GC) mirroring the Unity recipe.

.DESCRIPTION
  Unity's recipe (external/buildscripts/build_win_no_cygwin.pl -> build_runtime_vs.pl) runs
  msbuild on msvc/mono.sln with:
    /p:Configuration=<Release|Debug> /p:Platform=x64 /p:MONO_TARGET_GC=boehm /p:MONO_USE_STATIC_C_RUNTIME=true
  The platform toolset is not pinned by the repo: DefaultPlatformToolset comes from the MSBuild
  of the Visual Studio used (Unity used VS2019 -> v142). Here it is an explicit parameter.
  This script builds the libmono-dynamic project (the project that produces the DLL) with the same properties.

.PARAMETER PlatformToolset  Default v143 (documented deviation: Unity used v142 / VS2019). Fails if not installed.
.PARAMETER WindowsSdkVersion  Default 10.0.26100.0; empty = let MSBuild choose the latest installed.
.PARAMETER Vanilla  Build the unmodified upstream base commit in a temporary worktree (comparison build).
.PARAMETER AllowDirty  Build even if the work tree or the bdwgc submodule has uncommitted changes.
#>
[CmdletBinding()]
param(
	[ValidateSet('Release', 'Debug')][string]$Configuration = 'Release',
	[string]$PlatformToolset = 'v143',
	[string]$WindowsSdkVersion = '10.0.26100.0',
	[switch]$Vanilla,
	[switch]$AllowDirty,
	[switch]$Clean,
	[string]$OutDir = ''
)

$ErrorActionPreference = 'Stop'
$customDir = $PSScriptRoot
$repo = Split-Path $customDir -Parent
$base = Get-Content (Join-Path $customDir 'upstream-base.json') -Raw | ConvertFrom-Json

function Invoke-Git([string]$dir, [string[]]$a) {
	$r = & git -C $dir @a 2>&1
	if ($LASTEXITCODE -ne 0) { throw "git $($a -join ' ') failed in $dir`n$r" }
	return ($r | Out-String).Trim()
}

# ---- toolchain ----
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
if (-not (Test-Path $vswhere)) { throw "vswhere.exe not found at $vswhere (Visual Studio Installer missing)." }
$msvcPattern = switch ($PlatformToolset) {
	'v141' { '^14\.1\d' } 'v142' { '^14\.2\d' } 'v143' { '^14\.(3|4)\d' } 'v145' { '^14\.5\d' }
	default { throw "Unknown PlatformToolset '$PlatformToolset' (known: v141 v142 v143 v145)." }
}
$found = $null
foreach ($inst in (& $vswhere -all -products * -requires Microsoft.Component.MSBuild -format json | ConvertFrom-Json)) {
	$msvcRoot = Join-Path $inst.installationPath 'VC\Tools\MSVC'
	if (-not (Test-Path $msvcRoot)) { continue }
	$ver = Get-ChildItem $msvcRoot -Directory | Where-Object { $_.Name -match $msvcPattern } | Sort-Object Name -Descending | Select-Object -First 1
	$msb = Join-Path $inst.installationPath 'MSBuild\Current\Bin\MSBuild.exe'
	if ($ver -and (Test-Path $msb)) { $found = @{ Inst = $inst; Msvc = $ver; MsBuild = $msb }; break }
}
if (-not $found) {
	throw "No installed Visual Studio provides the C++ compiler for platform toolset $PlatformToolset (MSVC version matching '$msvcPattern'). Unity's recipe expects v142 (VS2019 build tools, MSVC 14.29). Install that component or pass -PlatformToolset with an installed one (see vswhere -all)."
}
$clExe = Join-Path $found.Msvc.FullName 'bin\Hostx64\x64\cl.exe'
if (-not (Test-Path $clExe)) { throw "cl.exe not found: $clExe" }
$clVersion = (Get-Item $clExe).VersionInfo.ProductVersion
$sdkRoot = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\Include'
$sdks = @(Get-ChildItem $sdkRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^10\.' } | ForEach-Object Name)
if ($WindowsSdkVersion -and ($sdks -notcontains $WindowsSdkVersion)) {
	throw "Windows SDK $WindowsSdkVersion not installed. Installed: $($sdks -join ', ')"
}
if (-not $sdks) { throw 'No Windows 10/11 SDK installed.' }
$sdkUsed = if ($WindowsSdkVersion) { $WindowsSdkVersion } else { ($sdks | Sort-Object { [version]$_ } -Descending | Select-Object -First 1) + ' (MSBuild default: latest)' }

# ---- source tree ----
$src = $repo
$worktree = $null
if ($Vanilla) {
	$worktree = Join-Path $customDir 'work\vanilla'
	if (Test-Path $worktree) { & git -C $repo worktree remove --force $worktree 2>&1 | Out-Null; Remove-Item $worktree -Recurse -Force -ErrorAction SilentlyContinue }
	Invoke-Git $repo @('fetch', '--depth', '1', 'upstream', $base.mono) | Out-Null
	Invoke-Git $repo @('worktree', 'add', '--detach', $worktree, $base.mono) | Out-Null
	Invoke-Git $worktree @('submodule', 'update', '--init', '--depth', '1', 'external/bdwgc') | Out-Null
	Invoke-Git (Join-Path $worktree "external/bdwgc") @("submodule", "update", "--init", "--depth", "1", "libatomic_ops") | Out-Null
	Invoke-Git $worktree @("submodule", "update", "--init", "--depth", "1", "external/corefx") | Out-Null
	$src = $worktree
	$AllowDirty = $true # fresh worktree
	$label = 'vanilla'
} else {
	Invoke-Git $repo @('submodule', 'update', '--init', '--depth', '1', 'external/bdwgc') | Out-Null
	Invoke-Git (Join-Path $repo "external/bdwgc") @("submodule", "update", "--init", "--depth", "1", "libatomic_ops") | Out-Null
	Invoke-Git $repo @("submodule", "update", "--init", "--depth", "1", "external/corefx") | Out-Null
	$label = 'custom'
}
$bdwgcDir = Join-Path $src 'external\bdwgc'
$dirty = (Invoke-Git $src @('status', '--porcelain', '--ignore-submodules=none')) + (Invoke-Git $bdwgcDir @('status', '--porcelain'))
if ($dirty -and -not $AllowDirty) { throw "Working tree is dirty (mono or external/bdwgc); commit or pass -AllowDirty.`n$dirty" }

$monoCommit = Invoke-Git $src @('rev-parse', 'HEAD')
$bdwgcCommit = Invoke-Git $bdwgcDir @('rev-parse', 'HEAD')

# ---- build ----
$props = [ordered]@{
	Configuration                  = $Configuration
	Platform                       = 'x64'
	MONO_TARGET_GC                 = 'boehm'
	MONO_USE_STATIC_C_RUNTIME      = 'true'
	DefaultPlatformToolset         = $PlatformToolset
	PlatformToolset                = $PlatformToolset
}
if ($WindowsSdkVersion) { $props['WindowsTargetPlatformVersion'] = $WindowsSdkVersion }
$msbArgs = @($props.GetEnumerator() | ForEach-Object { "/p:$($_.Key)=$($_.Value)" })
$target = if ($Clean) { 'Clean,Build' } else { 'Build' }
$msbArgs += @("/t:$target", '/nologo', '/v:minimal')
$proj = Join-Path $src 'msvc\libmono-dynamic.vcxproj'

Write-Host "MSBuild: $($found.MsBuild)`nToolset: $PlatformToolset (MSVC $($found.Msvc.Name), cl $clVersion)`nSDK: $sdkUsed`nSource: $src ($label)"
# the msvc custom build steps call batch files from the current dir (cmd must search it)
Remove-Item Env:NoDefaultCurrentDirectoryInExePath -ErrorAction SilentlyContinue
$t0 = Get-Date
& $found.MsBuild $proj @msbArgs
if ($LASTEXITCODE -ne 0) { throw "MSBuild failed ($LASTEXITCODE)" }
$buildSeconds = [int]((Get-Date) - $t0).TotalSeconds

# ---- collect ----
$bin = Join-Path $src "msvc\build\boehm\x64\bin\$Configuration"
$dll = Join-Path $bin 'mono-2.0-bdwgc.dll'
if (-not (Test-Path $dll)) { throw "Expected output missing: $dll" }
if (-not $OutDir) { $OutDir = Join-Path $customDir "out\$label\$Configuration" }
New-Item -ItemType Directory -Force $OutDir | Out-Null
Copy-Item $dll $OutDir -Force
$pdb = Join-Path $bin 'mono-2.0-bdwgc.pdb'
if (Test-Path $pdb) { Copy-Item $pdb $OutDir -Force }

$manifest = [ordered]@{
	variant            = $label
	builtAtUtc         = (Get-Date).ToUniversalTime().ToString('o')
	buildSeconds       = $buildSeconds
	monoCommit         = $monoCommit
	bdwgcCommit        = $bdwgcCommit
	upstreamMonoBase   = $base.mono
	upstreamBdwgcBase  = $base.bdwgc
	upstreamBranch     = $base.branch
	configuration      = $Configuration
	msbuildProperties  = $props
	msbuildExe         = $found.MsBuild
	msvcToolsetDir     = $found.Msvc.Name
	compilerVersion    = $clVersion
	platformToolset    = $PlatformToolset
	windowsSdk         = $sdkUsed
	dirty              = [bool]$dirty
	deviationsFromUnityRecipe = @("builds only msvc/libmono-dynamic.vcxproj instead of mono.sln", "platform toolset $PlatformToolset instead of v142 (VS2019, linker 14.29)")
	dll                = 'mono-2.0-bdwgc.dll'
	dllSize            = (Get-Item $dll).Length
	dllSha256          = (Get-FileHash $dll -Algorithm SHA256).Hash.ToLower()
}
$manifest | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $OutDir 'manifest.json') -Encoding utf8
Write-Host "Output: $OutDir"

if ($worktree) { & git -C $repo worktree remove --force $worktree 2>&1 | Out-Null }
