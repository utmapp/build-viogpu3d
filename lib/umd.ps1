# The user-mode half, all built from the Mesa fork: the Neptune Direct3D
# driver (neptune_umd.dll), the Venus Vulkan ICD (vulkan_virtio.dll) and the
# OpenGL ICD (viogpu_gl.dll), which is Mesa's gallium d3d12 driver behind its
# WGL frontend, running on top of Neptune's Direct3D 12 the way Microsoft's
# OpenGL Compatibility Pack (GLOn12) does.
#
# Mesa is configured per architecture into two build directories:
# build\umd\<arch> for Neptune and Venus, and build\gl\<arch> for the OpenGL
# ICD. "Just Neptune" and "just Venus" are a choice of ninja targets inside the
# first. OpenGL has its own configuration because it needs Mesa's GLSL
# compiler, so the Direct3D and Vulkan drivers stay exactly what they are
# without it.
#
# Neptune and Venus need neither LLVM, a GLSL compiler nor flex/bison. The
# OpenGL ICD needs win_flex and win_bison on PATH (see README.md), and the
# DXIL validator (dxil.dll) from the Windows SDK, which it signs its shaders
# with and which ships next to it.

# Meson target names, as "meson introspect --targets" reports them.
$script:UmdTargets = @{
    neptune = @{ Library = 'neptune_umd' }
    venus   = @{ Library = 'vulkan_virtio'; Manifest = 'virtio_icd' }
    gl      = @{ Library = 'viogpu_gl' }
}

# Which Mesa configuration builds a component.
function Get-UmdFlavor { param([string]$Component) if ($Component -eq 'gl') { return 'gl' } return 'umd' }

function Get-UmdBuildDir {
    param([string]$Arch, [string]$Flavor = 'umd')
    return (Join-Path $script:BuildRoot "$Flavor\$Arch")
}

# The DXIL validator the OpenGL ICD of each Mesa architecture loads from its
# own directory. One package directory holds several architectures, so each
# gets its own name. ARM64EC code runs in x64 processes, which load the x64
# validator.
$script:DxilNames = @{
    x86     = 'dxil_x86.dll'
    x64     = 'dxil_x64.dll'
    arm64   = 'dxil_arm64.dll'
    arm64ec = 'dxil_x64.dll'
}
$script:DxilSdkArch = @{ 'dxil_x86.dll' = 'x86'; 'dxil_x64.dll' = 'x64'; 'dxil_arm64.dll' = 'arm64' }

# The Windows SDK's dxil.dll for one of the names above.
function Find-DxilValidator {
    param([string]$Name)
    $sdkArch = $script:DxilSdkArch[$Name]
    $environment = Get-VsEnvironment (Get-HostArch)
    $bin = $environment['WindowsSdkVerBinPath']
    if (-not $bin) { throw 'The Visual Studio environment names no Windows SDK (WindowsSdkVerBinPath); the OpenGL ICD needs its dxil.dll.' }
    $path = Join-Path $bin "$sdkArch\dxil.dll"
    if (-not (Test-Path -LiteralPath $path)) { throw "`"$path`" not found; the OpenGL ICD needs the Windows SDK's DXIL validator." }
    return $path
}

# What a build left behind, per component: file paths and the Mesa revision
# they were built from. Packaging reads this instead of guessing paths, and it
# is what keeps a stale build from being stamped with today's commit.
# Each Mesa configuration keeps its own record in its own build directory, so
# starting one over (-Clean, another checkout) forgets only its own outputs.
function Get-UmdRecordPath {
    param([string]$Arch, [string]$Flavor = 'umd')
    return (Join-Path (Get-UmdBuildDir $Arch $Flavor) 'viogpu3d-outputs.json')
}

# The records of both configurations of one architecture, as one object.
function Read-UmdRecord {
    param([string]$Arch)
    $record = [pscustomobject]@{}
    foreach ($flavor in @('umd', 'gl')) {
        $part = Read-JsonFile (Get-UmdRecordPath $Arch $flavor)
        if ($null -eq $part) { continue }
        foreach ($property in $part.PSObject.Properties) {
            if ((Get-UmdFlavor $property.Name) -ne $flavor) { continue }
            $record | Add-Member -NotePropertyName $property.Name -NotePropertyValue $property.Value -Force
        }
    }
    return $record
}

function Save-UmdRecord {
    param([string]$Arch, [string]$Component, $Value)
    $path = Get-UmdRecordPath $Arch (Get-UmdFlavor $Component)
    $record = Read-JsonFile $path
    if ($null -eq $record) { $record = [pscustomobject]@{} }
    $record | Add-Member -NotePropertyName $Component -NotePropertyValue $Value -Force
    Confirm-Directory (Split-Path -Parent $path)
    Write-JsonFile $path $record
}

# ---------------------------------------------------------------------------
#  Tools: Meson and Ninja in a private virtual environment, so the build does
#  not depend on (or change) whatever Python packages the machine has.
# ---------------------------------------------------------------------------
function Find-Python {
    foreach ($candidate in @(@('python.exe'), @('py.exe', '-3'))) {
        $command = Get-Command $candidate[0] -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $command) { continue }
        $prefix = @($candidate | Select-Object -Skip 1)
        # The Microsoft Store placeholder is also called python.exe; make sure
        # this one runs.
        $probe = Invoke-Tool -FilePath $command.Source -Capture -AllowFailure `
            -Arguments ($prefix + @('-c', 'import sys; print(sys.version_info >= (3, 9))'))
        if ($script:LastToolExitCode -eq 0 -and $probe -match 'True') {
            return [pscustomobject]@{ FilePath = $command.Source; Prefix = $prefix }
        }
    }
    throw 'Python 3.9 or newer not found on PATH.'
}

$script:UmdTools = $null
function Initialize-UmdTools {
    if ($script:UmdTools) { return }

    $venv = Join-Path $script:BuildRoot 'tools\venv'
    $python = Join-Path $venv 'Scripts\python.exe'
    $requirements = Join-Path $script:RepoRoot 'meson\requirements.txt'
    $installed = Join-Path $venv 'requirements.txt'

    $current = (Test-Path -LiteralPath $python) -and (Test-Path -LiteralPath $installed) -and
               ([System.IO.File]::ReadAllText($installed) -eq [System.IO.File]::ReadAllText($requirements))
    if (-not $current) {
        Write-Step 'Preparing Meson and Ninja'
        $system = Find-Python
        Reset-Directory $venv
        Invoke-Tool -FilePath $system.FilePath -Arguments ($system.Prefix + @('-m', 'venv', $venv))
        Invoke-Tool -FilePath $python -Arguments @(
            '-m', 'pip', 'install', '--disable-pip-version-check', '--quiet', '-r', $requirements)
        Copy-Item -LiteralPath $requirements -Destination $installed
        Write-Ok "Installed into $venv"
    }

    $scripts = Join-Path $venv 'Scripts'

    # Mesa looks for "python3", and a Windows venv has only python.exe, so
    # Meson would find whatever python3.exe is on PATH (another install, or the
    # Microsoft Store placeholder), without mako. A copy of the venv launcher
    # under that name runs the venv's interpreter.
    $python3 = Join-Path $scripts 'python3.exe'
    if (-not (Test-Path -LiteralPath $python3) -or
        (Get-Item -LiteralPath $python3).Length -ne (Get-Item -LiteralPath $python).Length) {
        Copy-Item -LiteralPath $python -Destination $python3 -Force
    }

    $script:UmdTools = [pscustomobject]@{
        Scripts = $scripts
        Meson   = Join-Path $scripts 'meson.exe'
        Ninja   = Join-Path $scripts 'ninja.exe'
    }
    foreach ($tool in @($script:UmdTools.Meson, $script:UmdTools.Ninja)) {
        if (-not (Test-Path -LiteralPath $tool)) { throw "`"$tool`" is missing; delete `"$venv`" and run again." }
    }
}

# The directory that holds win_flex.exe and win_bison.exe, for Mesa's GLSL
# compiler: from PATH, from WinGet's package directory, or else a pinned
# release of WinFlexBison downloaded once into build\tools and checked
# against its SHA-256, so a machine without it (a CI runner) still builds the
# OpenGL ICD. win_bison finds its m4 data next to where it really lives, so the
# links WinGet puts in WinGet\Links are not used.
$script:FlexBisonRelease = @{
    Version = '2.5.25'
    Url     = 'https://github.com/lexxmark/winflexbison/releases/download/v2.5.25/win_flex_bison-2.5.25.zip'
    Sha256  = '8d324b62be33604b2c45ad1dd34ab93d722534448f55a16ca7292de32b6ac135'
}

# An installed WinFlexBison: the directory, $null when there is none. Half an
# installation (one tool, or the two in different places) is an error, so the
# build does not quietly use something else.
function Find-FlexBisonDirectory {
    $dirs = @()
    foreach ($tool in 'win_flex.exe', 'win_bison.exe') {
        $path = $null
        $command = Get-Command $tool -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command -and $command.Source -notmatch '\\WinGet\\Links\\') { $path = $command.Source }
        if (-not $path -and $env:LOCALAPPDATA) {
            $packages = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
            $found = Get-ChildItem -Path $packages -Filter $tool -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($found) { $path = $found.FullName }
        }
        if ($path) { $dirs += (Split-Path -Parent $path) }
    }
    if ($dirs.Count -eq 0) { return $null }
    if ($dirs.Count -eq 1 -or $dirs[0] -ne $dirs[1]) {
        throw "Found only part of WinFlexBison ($($dirs -join ', ')): win_flex.exe and win_bison.exe must be installed together (winget install WinFlexBison.win_flex_bison), or neither, and the build downloads them."
    }
    return $dirs[0]
}

function Find-FlexBison {
    $dir = Find-FlexBisonDirectory
    if ($dir) { return $dir }

    # The download lives in a directory named after the pinned version, and
    # counts only when its stamp, written last, holds the pinned SHA-256: an
    # interrupted extraction or an older pin is fetched again. The directory
    # is trusted like the rest of build\, whose scripts the build runs anyway.
    $release = $script:FlexBisonRelease
    $tools = Join-Path $script:BuildRoot 'tools'
    $dir = Join-Path $tools "winflexbison-$($release.Version)"
    $stamp = Join-Path $dir 'viogpu3d-sha256.txt'
    if ((Test-Path -LiteralPath $stamp) -and ([System.IO.File]::ReadAllText($stamp).Trim() -eq $release.Sha256)) { return $dir }

    Write-Info "WinFlexBison not found; downloading $($release.Url)"
    Confirm-Directory $tools
    # A private scratch directory, moved into place only when complete, so a
    # build that runs at the same time never sees half of it.
    $scratch = Join-Path $tools ("winflexbison-download-" + [guid]::NewGuid().ToString('N'))
    Confirm-Directory $scratch
    try {
        $zip = Join-Path $scratch 'winflexbison.zip'
        $protocol = [Net.ServicePointManager]::SecurityProtocol
        $progress = $ProgressPreference
        try {
            # Windows PowerShell 5.1 on older .NET defaults to TLS 1.0, which
            # GitHub refuses; SystemDefault (0) already negotiates TLS 1.2+.
            if ($protocol -ne 0) { [Net.ServicePointManager]::SecurityProtocol = $protocol -bor [Net.SecurityProtocolType]::Tls12 }
            $ProgressPreference = 'SilentlyContinue'
            Invoke-WebRequest -Uri $release.Url -OutFile $zip -UseBasicParsing
        } catch {
            throw "Could not download WinFlexBison from $($release.Url): $($_.Exception.Message). Install it instead (winget install WinFlexBison.win_flex_bison) or put win_flex.exe and win_bison.exe on PATH; see README.md."
        } finally {
            [Net.ServicePointManager]::SecurityProtocol = $protocol
            $ProgressPreference = $progress
        }
        $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
        if ($hash -ne $release.Sha256) { throw "WinFlexBison download has SHA-256 $hash, expected $($release.Sha256)." }
        $unpacked = Join-Path $scratch 'winflexbison'
        Expand-Archive -LiteralPath $zip -DestinationPath $unpacked
        foreach ($tool in 'win_flex.exe', 'win_bison.exe') {
            if (-not (Test-Path -LiteralPath (Join-Path $unpacked $tool))) { throw "The WinFlexBison release has no $tool." }
        }
        [System.IO.File]::WriteAllText((Join-Path $unpacked 'viogpu3d-sha256.txt'), $release.Sha256)

        # An incomplete copy from an interrupted run has no matching stamp.
        if (Test-Path -LiteralPath $dir) {
            if (-not ((Test-Path -LiteralPath $stamp) -and ([System.IO.File]::ReadAllText($stamp).Trim() -eq $release.Sha256))) {
                Remove-Item -LiteralPath $dir -Recurse -Force
            }
        }
        if (-not (Test-Path -LiteralPath $dir)) {
            try {
                Move-Item -LiteralPath $unpacked -Destination $dir
            } catch {
                # Another build put a complete copy there first.
                if (-not (Test-Path -LiteralPath $stamp)) { throw }
            }
        }
    } finally {
        Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
    }
    Write-Ok $dir
    return $dir
}

# Meson has no ARM64EC machine: for an aarch64 cross build it passes
# /MACHINE:ARM64 to lib and link, which reject /arm64EC objects. The ARM64EC
# cross file points ar/c_ld/cpp_ld at two small wrappers that rewrite the
# switch; they are built here, once, with the host compiler.
function Initialize-Arm64EcShim {
    $dir = Join-Path $script:BuildRoot 'tools\arm64ec'
    $source = Join-Path $script:RepoRoot 'meson\arm64ec-shim.c'
    $outputs = @((Join-Path $dir 'arm64ec-lib.exe'), (Join-Path $dir 'arm64ec-link.exe'))

    $stale = $false
    foreach ($output in $outputs) {
        if (-not (Test-Path -LiteralPath $output) -or
            (Get-Item -LiteralPath $output).LastWriteTimeUtc -lt (Get-Item -LiteralPath $source).LastWriteTimeUtc) {
            $stale = $true
        }
    }
    if ($stale) {
        Write-Info 'Building the ARM64EC linker wrappers'
        Confirm-Directory $dir
        $environment = Get-VsEnvironment (Get-HostArch)
        foreach ($variant in @(@('SHIM_LIB', 'arm64ec-lib'), @('SHIM_LINK', 'arm64ec-link'))) {
            Invoke-Tool -FilePath cl.exe -Environment $environment -WorkingDirectory $dir -Capture -Arguments @(
                '/nologo', '/O2', "/D$($variant[0])", "/Fe:$($variant[1]).exe", "/Fo:$($variant[1]).obj", $source) | Out-Null
        }
    }
    return $dir
}

function Get-UmdEnvironment {
    param([string]$Arch, $Revision)

    $environment = Get-VsEnvironment $Arch
    $paths = @($script:UmdTools.Scripts)
    if ($Arch -eq 'arm64ec') { $paths += (Initialize-Arm64EcShim) }
    Add-EnvironmentPath $environment $paths

    # A developer prompt puts Visual Studio's own, older ninja on PATH. Meson
    # regenerates with whichever it finds first, and that one cannot read the
    # build log ours wrote, which forces a full rebuild. Pin it.
    $environment['NINJA'] = $script:UmdTools.Ninja

    # Mesa stamps the first ten characters of this (or of HEAD) into its
    # binaries; the override is how an uncommitted tree gets its "+" marker.
    $environment.Remove('MESA_GIT_SHA1_OVERRIDE')
    if ($Revision.Dirty) { $environment['MESA_GIT_SHA1_OVERRIDE'] = $Revision.Token }
    return $environment
}

function Get-MesonOptions {
    param([string]$Arch, [string]$Version, [string]$Flavor = 'umd')
    if ($Flavor -eq 'gl') {
        return @(
            '--cross-file', (Join-Path $script:RepoRoot "meson\cross-$Arch.txt"),
            '--default-library=static',
            '-Db_vscrt=mt',
            '-Dbuildtype=release',
            '-Ddebug=true',
            '-Db_ndebug=true',
            # Only the gallium d3d12 driver behind the WGL frontend. No
            # software rasterizer: without Direct3D 12 (the DXMT backend) the
            # ICD offers no pixel formats, and opengl32 falls back to
            # Microsoft's own, as it does with no ICD at all.
            '-Dplatforms=windows',
            '-Dllvm=disabled',
            '-Dgallium-drivers=d3d12',
            '-Dgallium-d3d12-graphics=enabled',
            '-Dgallium-d3d12-video=disabled',
            '-Dvulkan-drivers=',
            '-Dvideo-codecs=',
            '-Dopengl=true',
            '-Degl=disabled',
            '-Dgles1=disabled',
            '-Dgles2=disabled',
            '-Dglx=disabled',
            '-Dneptune=false',
            '-Dgallium-wgl-dll-name=viogpu_gl',
            "-Dmicrosoft-dxil-dll-name=$($script:DxilNames[$Arch])"
        )
    }
    return @(
        '--cross-file', (Join-Path $script:RepoRoot "meson\cross-$Arch.txt"),
        # Statically linked, with the static CRT: the drivers ship without any
        # runtime DLL next to them.
        '--default-library=static',
        '-Db_vscrt=mt',
        # An optimised build that still writes PDBs. Development builds and
        # signed releases are the same binaries.
        '-Dbuildtype=release',
        '-Ddebug=true',
        '-Db_ndebug=true',
        # Only Neptune and Venus.
        '-Dplatforms=windows',
        '-Dllvm=disabled',
        '-Dgallium-drivers=',
        '-Dvulkan-drivers=virtio',
        '-Dvideo-codecs=',
        '-Dopengl=false',
        '-Degl=disabled',
        '-Dgles1=disabled',
        '-Dgles2=disabled',
        '-Dglx=disabled',
        '-Dneptune=true',
        '-Dnpt_wine=false',
        '-Dnpt_umd=ddi',
        # Windows requires the UMD file version to equal the INF DriverVer.
        "-Dnpt_umd_version=$Version"
    )
}

# ---------------------------------------------------------------------------
#  Build one architecture (x86, x64, arm64 or arm64ec)
# ---------------------------------------------------------------------------
function Build-UmdArch {
    param(
        [string]$Arch,
        [string[]]$Components,
        [string]$Version,
        $Revision,
        [switch]$Clean
    )

    # One configuration at a time; the record they write is shared.
    foreach ($flavor in @('umd', 'gl')) {
        $mine = @($Components | Where-Object { (Get-UmdFlavor $_) -eq $flavor })
        if ($mine) { Build-UmdConfiguration -Arch $Arch -Flavor $flavor -Components $mine -Version $Version -Revision $Revision -Clean:$Clean }
    }
}

function Build-UmdConfiguration {
    param(
        [string]$Arch,
        [string]$Flavor,
        [string[]]$Components,
        [string]$Version,
        $Revision,
        [switch]$Clean
    )

    Write-Step "Mesa $Arch`: $($Components -join ' + ')"
    Initialize-UmdTools

    $dir = Get-UmdBuildDir $Arch $Flavor
    $environment = Get-UmdEnvironment $Arch $Revision
    if ($Flavor -eq 'gl') { Add-EnvironmentPath $environment @(Find-FlexBison) }
    $options = Get-MesonOptions $Arch $Version $Flavor

    # Reconfigure only when the configuration changed. The first line is the
    # source directory: Meson cannot repoint a build directory, so a different
    # checkout starts over.
    $stampPath = Join-Path $dir 'viogpu3d-configuration.txt'
    $stamp = (@($script:UmdSource) + $options) -join "`n"
    $previous = $null
    if (Test-Path -LiteralPath $stampPath) { $previous = [System.IO.File]::ReadAllText($stampPath) }

    $sameSource = ($null -ne $previous) -and (($previous -split "`n")[0] -eq $script:UmdSource)
    if ((Test-Path -LiteralPath $dir) -and ($Clean -or -not $sameSource)) {
        Write-Info "Removing $dir"
        Remove-Item -LiteralPath $dir -Recurse -Force
        $previous = $null
    }

    if ($previous -ne $stamp -or -not (Test-Path -LiteralPath (Join-Path $dir 'build.ninja'))) {
        $arguments = @('setup')
        if (Test-Path -LiteralPath (Join-Path $dir 'meson-private\coredata.dat')) { $arguments += '--reconfigure' }
        $arguments += @($dir, $script:UmdSource) + $options
        Invoke-Tool -FilePath $script:UmdTools.Meson -Arguments $arguments -Environment $environment
        Write-TextFile $stampPath $stamp
    }

    # Map each component to its ninja targets and output files.
    $targets = Read-JsonFile (Join-Path $dir 'meson-info\intro-targets.json')
    $outputs = @{}
    $ninjaTargets = @()
    foreach ($component in $Components) {
        $entry = @{ revision = $Revision.Token }
        foreach ($kind in $script:UmdTargets[$component].Keys) {
            $name = $script:UmdTargets[$component][$kind]
            $target = @($targets | Where-Object { $_.name -eq $name })
            if ($target.Count -ne 1) { throw "The Mesa source has no single `"$name`" build target; is this the fork with Neptune?" }
            $file = [System.IO.Path]::GetFullPath($target[0].filename[0])
            $entry[$kind.ToLowerInvariant()] = $file
            $ninjaTargets += $file.Substring($dir.Length + 1).Replace('\', '/')
        }
        $outputs[$component] = $entry
    }

    Invoke-Tool -FilePath $script:UmdTools.Ninja -Arguments (@('-C', $dir) + $ninjaTargets) -Environment $environment

    $symbols = Join-Path $script:OutRoot "symbols\$Arch"
    Confirm-Directory $symbols
    foreach ($component in $Components) {
        $library = $outputs[$component]['library']
        if (-not (Test-Path -LiteralPath $library)) { throw "`"$library`" was not built." }
        $pdb = [System.IO.Path]::ChangeExtension($library, '.pdb')
        if (Test-Path -LiteralPath $pdb) { Copy-Item -LiteralPath $pdb -Destination $symbols -Force }
        Save-UmdRecord $Arch $component ([pscustomobject]$outputs[$component])
        Write-Ok $library
    }
}

# ---------------------------------------------------------------------------
#  ARM64X
#
#  Windows on ARM runs native ARM64 processes and, under emulation, x64 ones
#  (ARM64EC is the ABI those use). No single DLL serves both, so each driver is
#  built twice, for arm64 and for arm64ec, and the two builds ship behind one
#  ARM64X front DLL that the loader resolves per process:
#
#    neptune_umd.dll     code-less forwarder to neptune_umd_arm64 / _ec
#    vulkan_virtio.dll   loader stub for vulkan_virtio_arm64 / _ec (the Vulkan
#                        loader uses GetProcAddress, which does not follow a
#                        forwarder into the DriverStore)
#    viogpu_gl.dll       loader stub for viogpu_gl_arm64 / _ec, for the same
#                        reason (opengl32 uses GetProcAddress too)
#
#  The tools that build the front DLLs live in the Mesa fork next to the
#  sources they are generated from.
# ---------------------------------------------------------------------------
$script:Arm64xTools = @{
    neptune = @{ Tool = 'src\virtio\neptune\triton\tools\make-arm64x.bat';     Name = 'neptune_umd' }
    venus   = @{ Tool = 'src\virtio\vulkan\tools\make-arm64x-vk.bat';          Name = 'vulkan_virtio' }
    gl      = @{ Tool = 'src\gallium\targets\wgl\arm64x\make-arm64x-wgl.bat'; Name = 'viogpu_gl' }
}

function Join-UmdArm64x {
    param([string[]]$Components)

    Write-Step "Mesa arm64x: $($Components -join ' + ')"
    $native = Read-UmdRecord 'arm64'
    $ec = Read-UmdRecord 'arm64ec'

    foreach ($component in $Components) {
        $dir = Get-UmdBuildDir 'arm64x' (Get-UmdFlavor $component)
        Confirm-Directory $dir
        $tool = Join-Path $script:UmdSource $script:Arm64xTools[$component].Tool
        if (-not (Test-Path -LiteralPath $tool)) { throw "`"$tool`" not found; the Mesa source cannot build the ARM64X $component." }

        $name = $script:Arm64xTools[$component].Name
        $files = @("$name.dll", "${name}_arm64.dll", "${name}_ec.dll")
        foreach ($file in $files) { Remove-Item -LiteralPath (Join-Path $dir $file) -Force -ErrorAction SilentlyContinue }

        $nativeLibrary = Get-JsonValue (Get-JsonValue $native $component) 'library'
        $ecLibrary = Get-JsonValue (Get-JsonValue $ec $component) 'library'
        if (-not $nativeLibrary -or -not $ecLibrary) { throw "ARM64X $component needs both the arm64 and the arm64ec build." }

        # Each tool enters its own arm64 developer environment.
        Invoke-Batch -Script $tool -Arguments @($nativeLibrary, $ecLibrary, $dir)
        foreach ($file in $files) {
            if (-not (Test-Path -LiteralPath (Join-Path $dir $file))) { throw "`"$file`" was not produced in `"$dir`"." }
        }

        $revisions = @($native.$component.revision, $ec.$component.revision) | Select-Object -Unique
        Save-UmdRecord 'arm64x' $component ([pscustomobject]@{
            revision = ($revisions -join ',')
            library  = (Join-Path $dir "$name.dll")
            manifest = (Get-JsonValue $native.$component 'manifest')
        })
        Write-Ok (Join-Path $dir "$name.dll")
    }
}

# ---------------------------------------------------------------------------
#  Staging
#
#  The kernel driver project packages whatever it finds, under fixed names, in
#  the one flat directory VIOGPU_UMD_DIR names. This assembles that directory
#  for a package and returns what went in.
# ---------------------------------------------------------------------------

# Returns the planned contents of the staged directory for $Package (x64,
# arm64 or arm64x): a list of Name/Source pairs, the Vulkan manifest to derive
# virtio_icd.json from, and the revisions involved. Missing is non-empty when
# something has not been built yet.
function Get-UmdStagePlan {
    param([string]$Package, [bool]$IncludeWow)

    $files = @()
    $missing = @()
    $revisions = @()
    $manifest = $null
    $record = Read-UmdRecord $Package

    foreach ($component in @('neptune', 'venus', 'gl')) {
        $entry = Get-JsonValue $record $component
        $library = Get-JsonValue $entry 'library'
        if (-not $library -or -not (Test-Path -LiteralPath $library)) { $missing += "$component ($Package)"; continue }
        $revisions += $entry.revision
        $name = [System.IO.Path]::GetFileNameWithoutExtension($library)
        $files += [pscustomobject]@{ Name = "$name.dll"; Source = $library }
        if ($Package -eq 'arm64x') {
            foreach ($view in @('arm64', 'ec')) {
                $files += [pscustomobject]@{ Name = "${name}_$view.dll"; Source = (Join-Path (Split-Path -Parent $library) "${name}_$view.dll") }
            }
        }
        if ($component -eq 'venus') { $manifest = Get-JsonValue $entry 'manifest' }
    }

    # The OpenGL ICD's DXIL validators, by the names its builds look for.
    $dxil = @()
    if (Get-JsonValue $record 'gl') {
        $dxil = @{ x64 = @('dxil_x64.dll'); arm64 = @('dxil_arm64.dll'); arm64x = @('dxil_arm64.dll', 'dxil_x64.dll') }[$Package]
    }

    # 32-bit applications run as WOW64 processes on both x64 and ARM64 Windows
    # and need a 32-bit driver; ARM64X has no 32-bit view. It gets its own file
    # name because it shares the DriverStore directory with the 64-bit one.
    if ($IncludeWow) {
        $entry = Get-JsonValue (Read-UmdRecord 'x86') 'neptune'
        $library = Get-JsonValue $entry 'library'
        if (-not $library -or -not (Test-Path -LiteralPath $library)) {
            $missing += 'neptune (x86)'
        } else {
            $revisions += $entry.revision
            $files += [pscustomobject]@{ Name = 'neptune_umd_x86.dll'; Source = $library }
        }
        $entry = Get-JsonValue (Read-UmdRecord 'x86') 'gl'
        $library = Get-JsonValue $entry 'library'
        if (-not $library -or -not (Test-Path -LiteralPath $library)) {
            $missing += 'gl (x86)'
        } else {
            $revisions += $entry.revision
            $files += [pscustomobject]@{ Name = 'viogpu_gl_x86.dll'; Source = $library }
            $dxil += 'dxil_x86.dll'
        }
    }
    foreach ($name in $dxil) {
        try {
            $files += [pscustomobject]@{ Name = $name; Source = (Find-DxilValidator $name) }
        } catch {
            $missing += "$name ($($_.Exception.Message))"
        }
    }

    foreach ($file in $files) {
        if (-not (Test-Path -LiteralPath $file.Source)) { $missing += $file.Name }
    }
    if ($manifest -and -not (Test-Path -LiteralPath $manifest)) { $missing += 'virtio_icd.json' }

    $distinct = @(($revisions -join ',') -split ',' | Where-Object { $_ } | Select-Object -Unique)
    return [pscustomobject]@{
        Package   = $Package
        Files     = $files
        Manifest  = $manifest
        Missing   = $missing
        Revisions = $distinct
    }
}

function Publish-UmdStage {
    param($Plan)

    $dir = Join-Path $script:OutRoot "umd\$($Plan.Package)"
    # Start empty: the kernel driver decides what to package, and what its INF
    # says, from which files exist here.
    Reset-Directory $dir
    foreach ($file in $Plan.Files) {
        Copy-Item -LiteralPath $file.Source -Destination (Join-Path $dir $file.Name)
    }

    # Mesa writes the manifest for its own install layout. In the DriverStore
    # the DLL sits next to it, and the path has to be explicitly relative: the
    # Vulkan loader resolves a bare file name through the system search path,
    # which does not include the DriverStore.
    $icd = Read-JsonFile $Plan.Manifest
    if (-not (Get-JsonValue $icd 'ICD')) { throw "`"$($Plan.Manifest)`" is not a Vulkan ICD manifest." }
    $icd.ICD.library_path = '.\vulkan_virtio.dll'
    Write-JsonFile (Join-Path $dir 'virtio_icd.json') $icd

    return [pscustomobject]@{
        Directory = $dir
        Files     = @($Plan.Files | ForEach-Object { $_.Name }) + @('virtio_icd.json')
        Revisions = $Plan.Revisions
    }
}
