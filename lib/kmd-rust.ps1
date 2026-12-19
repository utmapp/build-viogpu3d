# The kernel-mode half when the driver repository is virtio-drivers-windows-rs:
# virtio_wddm_rs.sys and its display agent, virtio_wddm_agent.exe, built with
# cargo.
#
# That repository packages with a shell script (dist.sh) for one architecture
# and its own user-mode drivers. What the script does is done here instead, so
# that the package gets this build's user-mode drivers for every architecture:
# the cargo build, the INF from the repository's virtio_wddm_rs.inx, and the
# staging of both under the names the INF uses.

$script:RustKmd = @{
    # The name of the .inx, and of the driver, INF and catalog in the package.
    Driver  = 'virtio_wddm_rs'
    # The cargo package, and the library it builds.
    Package = 'virtio-gpu-wddm-rs'
    Library = 'virtio_gpu_wddm_rs'
    # The display agent, a user-mode service the INF installs: its manifest,
    # and the program it builds.
    AgentManifest = 'agent\Cargo.toml'
    Agent         = 'virtio_wddm_agent'
}

# RUSTFLAGS for the agent. The repository's .cargo\config.toml links for the
# kernel, and cargo merges its target rustflags with any other configuration's:
# only RUSTFLAGS replaces them.
$script:RustAgentFlags = '-Z unstable-options -C linker-flavor=msvc-lld -C control-flow-guard=yes -C target-feature=+crt-static'

# A package's kernel driver: the target cargo builds, and the decoration of
# the INF's models section.
$script:RustKmdTargets = @{
    x64    = @{ Triple = 'x86_64-pc-windows-msvc';  Inf = 'NTamd64'; Vs = 'x64' }
    arm64  = @{ Triple = 'aarch64-pc-windows-msvc'; Inf = 'NTarm64'; Vs = 'arm64' }
    arm64x = @{ Triple = 'aarch64-pc-windows-msvc'; Inf = 'NTarm64'; Vs = 'arm64' }
}

function Get-RustKmdTemplate { return (Join-Path $script:KmdSource "$($script:RustKmd.Driver).inx") }

# The version in the template's DriverVer, as Windows prints it: the template
# pads the fields ("20.15.00001.00001").
function Get-RustKmdVersion {
    $template = Get-RustKmdTemplate
    foreach ($line in [System.IO.File]::ReadAllLines($template)) {
        if ($line -match '^\s*DriverVer\s*=[^,]*,\s*(\d+)\.(\d+)\.(\d+)\.(\d+)\s*$') {
            return (@($Matches[1], $Matches[2], $Matches[3], $Matches[4]) | ForEach-Object { [int]$_ }) -join '.'
        }
    }
    throw "`"$template`" has no DriverVer with a four-part version."
}

# ---------------------------------------------------------------------------
#  Tools
# ---------------------------------------------------------------------------

# cargo and rustup, as rustup installs them: on PATH, or in the user's
# profile when this process was started before PATH was updated.
function Find-RustTool {
    param([string]$Name)
    $command = Get-Command "$Name.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Source }
    $cargoHome = $env:CARGO_HOME
    if (-not $cargoHome) { $cargoHome = Join-Path $env:USERPROFILE '.cargo' }
    $candidate = Join-Path $cargoHome "bin\$Name.exe"
    if (Test-Path -LiteralPath $candidate) { return $candidate }
    throw "$Name.exe not found. Install Rust with rustup (https://rustup.rs); the driver repository names the toolchain it needs."
}

# The environment cargo runs in: a Visual Studio environment for the host
# (the build scripts of the driver's dependencies are host programs), LLVM,
# and the kit the driver's bindings are generated from.
function Get-RustKmdEnvironment {
    $environment = Get-VsEnvironment (Get-HostArch)
    $llvm = Find-Llvm
    Add-EnvironmentPath $environment @((Split-Path -Parent (Find-RustTool 'cargo')), $llvm)
    $environment['LIBCLANG_PATH'] = $llvm

    # The driver repository's build scripts take the kit from these (on Linux
    # from its ewdk.env, which names the same variables). No VFSOVERLAY: that
    # is for a case-sensitive file system.
    $sdk = $environment['WindowsSdkDir'].TrimEnd('\')
    $version = $environment['WindowsSDKVersion'].TrimEnd('\')
    if (-not (Test-Path -LiteralPath (Join-Path $sdk "Include\$version\km\wdm.h"))) {
        throw "The Windows Driver Kit for $version is not installed (no Include\$version\km\wdm.h in `"$sdk`")."
    }
    $environment['WINSDKDIR'] = $sdk.Replace('\', '/')
    $environment['WINSDKVER'] = $version
    $environment['VCTOOLSDIR'] = $environment['VCToolsInstallDir'].TrimEnd('\').Replace('\', '/')
    $environment.Remove('VFSOVERLAY')
    return $environment
}

# The driver is built with its own standard library (build-std in the
# repository's .cargo\config.toml), which needs the toolchain's sources.
# rustup installs the toolchain that rust-toolchain.toml names on first use,
# but not this component.
function Confirm-RustSource {
    param([hashtable]$Environment)
    $rustc = Find-RustTool 'rustc'
    $sysroot = (Invoke-Tool -FilePath $rustc -Arguments @('--print', 'sysroot') -Capture `
                            -Environment $Environment -WorkingDirectory $script:KmdSource).Trim()
    if (Test-Path -LiteralPath (Join-Path $sysroot 'lib\rustlib\src\rust\library\core')) { return }
    Write-Info 'Installing the Rust standard library sources (rust-src)'
    Invoke-Tool -FilePath (Find-RustTool 'rustup') -Arguments @('component', 'add', 'rust-src') `
                -Environment $Environment -WorkingDirectory $script:KmdSource
}

# ---------------------------------------------------------------------------
#  The INF
#
#  The repository's .inx is written for its own x64 package. The lines which
#  depend on the package are replaced: the date and version, the architecture
#  of the models section, the user-mode files and the registry values that
#  name them. Everything else is the driver's and is kept as it is. Each
#  replacement has to find what it replaces, so a template that changed shape
#  fails here and does not give a wrong INF.
# ---------------------------------------------------------------------------
function New-RustKmdInf {
    param(
        [string]$Path,
        [string]$Package,
        [string]$Version,
        # The staged user-mode files, as they are named in the package.
        [string[]]$UmdFiles,
        $Revisions
    )

    $driver = $script:RustKmd.Driver
    $template = Get-RustKmdTemplate
    $decoration = $script:RustKmdTargets[$Package].Inf
    $sys = "$driver.sys"
    # The files of the driver repository's own build, which the INF keeps.
    $kernelSide = @($sys, "$($script:RustKmd.Agent).exe")

    foreach ($required in @('neptune_umd.dll', 'vulkan_virtio.dll', 'virtio_icd.json')) {
        if ($UmdFiles -notcontains $required) { throw "The staged user-mode files lack $required." }
    }

    # The Direct3D 9 slot is "<>", dxgkrnl's word for no driver: Windows then
    # serves Direct3D 9 through D3D9On12 on the Direct3D 12 driver.
    $registry = @('HKR,, UserModeDriverName,          %REG_MULTI_SZ%, "<>",%13%\neptune_umd.dll,%13%\neptune_umd.dll,%13%\neptune_umd.dll')
    if ($UmdFiles -contains 'neptune_umd_x86.dll') {
        $registry += 'HKR,, UserModeDriverNameWow,       %REG_MULTI_SZ%, "<>",%13%\neptune_umd_x86.dll,%13%\neptune_umd_x86.dll,%13%\neptune_umd_x86.dll'
    }
    $vulkan = 'HKR,, VulkanDriverName,            %REG_SZ%,       %13%\virtio_icd.json'

    $done = @{ DriverVer = 0; Models = 0; SourceFiles = 0; CopyFiles = 0; UserModeDriverName = 0; VulkanDriverName = 0 }
    $output = @(
        ";",
        "; Generated from $driver.inx for the $Package package. Built from:",
        ";   $((Split-Path -Leaf $script:KmdSource).PadRight(28)) $($Revisions.Kmd)",
        ";   $('mesa'.PadRight(28)) $($Revisions.Umd)"
    )

    $lines = [System.IO.File]::ReadAllLines($template)
    # The files the template installs next to the driver are its own user-mode
    # drivers; the section which copies them is found by their names.
    $templateFiles = @(Get-InfSection $lines 'SourceDisksFiles' | ForEach-Object { ($_ -split '=')[0].Trim() } |
                       Where-Object { $kernelSide -notcontains $_ })

    $section = ''
    $replaced = $false
    foreach ($line in $lines) {
        $text = ($line -replace ';.*$', '').Trim()

        if ($text -match '^\[(.+)\]$') {
            $section = $Matches[1].Trim()
            $replaced = $false
            if ($section -match '\.NTamd64(\.|$)') { $done.Models++ }
            $output += ($line -replace 'NTamd64', $decoration)
            continue
        }
        if (-not $text) { if (-not $replaced) { $output += $line }; continue }

        if ($section -ieq 'Version' -and $text -match '^DriverVer\s*=') {
            # Local time, as stampinf writes it; New-Catalog tells inf2cat so.
            $output += "DriverVer = $((Get-Date).ToString('MM\/dd\/yyyy')),$Version"
            $done.DriverVer++
            continue
        }
        if ($section -ieq 'Manufacturer' -and $text -match 'NTamd64') {
            $output += ($line -replace 'NTamd64', $decoration)
            continue
        }
        if ($section -ieq 'SourceDisksFiles') {
            if ($kernelSide -contains (($text -split '=')[0].Trim())) { $output += $line; continue }
            if (-not $replaced) {
                $output += @($UmdFiles | ForEach-Object { "$_ = 1,," })
                $output += ''
                $replaced = $true
                $done.SourceFiles++
            }
            continue
        }
        if ($templateFiles -icontains (($text -split ',')[0].Trim())) {
            if (-not $replaced) {
                $output += @($UmdFiles | ForEach-Object { "$_,,,0" })
                $output += ''
                $replaced = $true
                $done.CopyFiles++
            }
            continue
        }
        if ($text -match '^HKR\s*,\s*,\s*UserModeDriverName\s*,') {
            $output += $registry
            $done.UserModeDriverName++
            continue
        }
        if ($text -match '^HKR\s*,\s*,\s*VulkanDriverName\s*,') {
            $output += $vulkan
            $done.VulkanDriverName++
            continue
        }
        $output += $line
    }

    foreach ($name in $done.Keys) {
        if ($done[$name] -ne 1) {
            throw "`"$template`" is not what this build knows how to complete: expected one $name to replace, found $($done[$name])."
        }
    }
    [System.IO.File]::WriteAllLines($Path, $output, [System.Text.Encoding]::ASCII)
}

# ---------------------------------------------------------------------------
#  Build
# ---------------------------------------------------------------------------

# Builds the display agent for a target and returns its program and symbols.
# A user-mode program: it links against the C runtime and the SDK of the
# target's Visual Studio environment, and has a target directory of its own,
# since its RUSTFLAGS would make cargo rebuild the driver's standard library
# each time the two alternate.
function Build-RustAgent {
    param($Target, [string]$Flavor, [switch]$Clean)

    $name = $script:RustKmd.Agent
    Write-Step "$name`: $Flavor | $($Target.Triple)"

    $environment = Get-VsEnvironment $Target.Vs
    Add-EnvironmentPath $environment @((Split-Path -Parent (Find-RustTool 'cargo')))
    $environment['RUSTFLAGS'] = $script:RustAgentFlags

    $targetDirectory = Join-Path $script:BuildRoot 'kmd\agent-target'
    $built = Join-Path $targetDirectory "$($Target.Triple)\$Flavor"
    if ($Clean -and (Test-Path -LiteralPath $built)) {
        Write-Info "Removing $built"
        Remove-Item -LiteralPath $built -Recurse -Force
    }

    $arguments = @('build', '--manifest-path', (Join-Path $script:KmdSource $script:RustKmd.AgentManifest),
                   '--target', $Target.Triple, '--target-dir', $targetDirectory)
    if ($Flavor -eq 'release') { $arguments += '--release' }
    Invoke-Tool -FilePath (Find-RustTool 'cargo') -Arguments $arguments -Environment $environment `
                -WorkingDirectory $script:KmdSource

    $files = @((Join-Path $built "$name.exe"), (Join-Path $built "$name.pdb"))
    foreach ($file in $files) {
        if (-not (Test-Path -LiteralPath $file)) { throw "The agent build succeeded but left no `"$file`"." }
    }
    return $files
}

# Builds the driver for one package and returns a directory with what the
# package takes from the kernel side: the driver, its symbols, its display
# agent and its INF.
function Build-RustKmd {
    param(
        [string]$Package,
        [string]$Configuration,
        # The staged user-mode files of the package.
        $Stage,
        $Revisions,
        [string]$Version,
        [switch]$Clean
    )

    $driver = $script:RustKmd.Driver
    $target = $script:RustKmdTargets[$Package]
    # Cargo's own names for the two profiles and their directories.
    $flavor = 'release'
    if ($Configuration -eq 'Debug') { $flavor = 'debug' }
    Write-Step "$driver`: $flavor | $($target.Triple)"

    $environment = Get-RustKmdEnvironment
    Confirm-RustSource $environment

    $targetDirectory = Join-Path $script:BuildRoot 'kmd\target'
    $built = Join-Path $targetDirectory "$($target.Triple)\$flavor"
    if ($Clean -and (Test-Path -LiteralPath $built)) {
        Write-Info "Removing $built"
        Remove-Item -LiteralPath $built -Recurse -Force
    }

    # The driver logs the revision it was built from, which its build script
    # reads from git; cargo runs that script again only when the file changed.
    # (The repository's dist.sh touches it for the same reason.)
    (Get-Item -LiteralPath (Join-Path $script:KmdSource 'gpu-wddm\build.rs')).LastWriteTime = Get-Date

    # The release profile strips the driver, and with it the .pdb that goes
    # into the package.
    $environment['CARGO_PROFILE_RELEASE_STRIP'] = 'false'

    $arguments = @('build', '--package', $script:RustKmd.Package, '--target', $target.Triple,
                   '--target-dir', $targetDirectory)
    if ($flavor -eq 'release') { $arguments += '--release' }
    Invoke-Tool -FilePath (Find-RustTool 'cargo') -Arguments $arguments -Environment $environment `
                -WorkingDirectory $script:KmdSource

    $library = Join-Path $built "$($script:RustKmd.Library).dll"
    $symbols = Join-Path $built "$($script:RustKmd.Library).pdb"
    foreach ($file in @($library, $symbols)) {
        if (-not (Test-Path -LiteralPath $file)) { throw "The driver build succeeded but left no `"$file`"." }
    }

    # Revisions of the driver from before the agent have no manifest for it,
    # and an INF which does not install it.
    $agent = @()
    if (Test-Path -LiteralPath (Join-Path $script:KmdSource $script:RustKmd.AgentManifest)) {
        $agent = Build-RustAgent -Target $target -Flavor $flavor -Clean:$Clean
    }

    $installed = Join-Path $script:BuildRoot "kmd\$Package"
    Reset-Directory $installed
    Copy-Item -LiteralPath $library -Destination (Join-Path $installed "$driver.sys")
    Copy-Item -LiteralPath $symbols -Destination (Join-Path $installed "$driver.pdb")
    foreach ($file in $agent) { Copy-Item -LiteralPath $file -Destination $installed }
    New-RustKmdInf -Path (Join-Path $installed "$driver.inf") -Package $Package -Version $Version `
                   -UmdFiles $Stage.Files -Revisions $Revisions
    Write-Ok (Join-Path $installed "$driver.sys")
    return $installed
}
