#Requires -Version 5.1
[CmdletBinding(DefaultParameterSetName = 'WithTemplates')]
param(
    [Parameter(Mandatory, ParameterSetName = 'WithTemplates')]
    [string] $TemplateBnf,

    [Parameter(Mandatory, ParameterSetName = 'WithTemplates')]
    [string] $TemplateBnl,

    [Parameter(Mandatory, ParameterSetName = 'WithoutTemplates')]
    [switch] $SkipTemplates,

    [ValidateSet('x64', 'arm64')]
    [string] $Architecture,
    [string] $SwiftRuntimeDirectory,
    [string] $MsvcRuntimeDirectory,
    [string] $Project,
    [string] $OutputDirectory,
    [string] $SwiftBuildSystem
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $repo 'dist\windows' }
if (-not $Project) {
    $projects = @(Get-ChildItem -LiteralPath (Join-Path $repo 'Windows') -Filter '*.csproj' -File -Recurse)
    if ($projects.Count -ne 1) { throw 'Specify the Windows application .csproj using -Project.' }
    $Project = $projects[0].FullName
}
$Project = (Resolve-Path -LiteralPath $Project).Path
if (-not $SkipTemplates) {
    $TemplateBnf = (Resolve-Path -LiteralPath $TemplateBnf).Path
    $TemplateBnl = (Resolve-Path -LiteralPath $TemplateBnl).Path
}
$swift = (Get-Command swift.exe -CommandType Application -ErrorAction Stop).Source
$dotnet = (Get-Command dotnet.exe -CommandType Application -ErrorAction Stop).Source

function Invoke-Native {
    param([string] $Program, [string[]] $Arguments)
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Program exited with status $LASTEXITCODE." }
}

function Get-PeMachine {
    param([string] $File)
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($File))
    try {
        if ($reader.ReadUInt16() -ne 0x5a4d) { throw "Missing DOS header: $File" }
        $reader.BaseStream.Position = 0x3c
        $reader.BaseStream.Position = $reader.ReadUInt32()
        if ($reader.ReadUInt32() -ne 0x4550) { throw "Missing PE header: $File" }
        return $reader.ReadUInt16()
    } finally {
        $reader.Dispose()
    }
}

$target = ((Invoke-Native $swift @('-print-target-info')) -join "`n" | ConvertFrom-Json).target.triple
$nativeArchitecture = switch -Regex ($target) {
    '^x86_64-.*-windows-msvc' { 'x64'; break }
    '^(arm64|aarch64)-.*-windows-msvc' { 'arm64'; break }
    default { throw "Swift target is not supported by this packaging script: $target" }
}
if ($Architecture -and $Architecture -ne $nativeArchitecture) {
    throw "Swift defaults to $nativeArchitecture. Use the $Architecture Windows toolchain to build this package."
}
$Architecture = $nativeArchitecture
$machine = if ($Architecture -eq 'x64') { 0x8664 } else { 0xaa64 }

if (-not $SwiftRuntimeDirectory) {
    # Official layout: Swift\{Toolchains,Runtimes}\<version>\usr\bin.
    $toolchain = (Get-Item -LiteralPath $swift).Directory.Parent.Parent
    $swiftRoot = $toolchain.Parent.Parent.FullName
    $swiftVersion = $toolchain.Name -replace '\+.*$', ''
    $installedRuntime = Join-Path $swiftRoot "Runtimes\$swiftVersion\usr\bin"
    $directories = @($installedRuntime) + @($env:Path -split ';')
    $SwiftRuntimeDirectory = $directories | Where-Object {
        $_ -and (Test-Path -LiteralPath (Join-Path $_ 'swiftCore.dll') -PathType Leaf)
    } | Select-Object -First 1
}
if (-not $SwiftRuntimeDirectory -or
    -not (Test-Path -LiteralPath (Join-Path $SwiftRuntimeDirectory 'swiftCore.dll') -PathType Leaf)) {
    throw 'Could not locate the Swift runtime DLLs. Set -SwiftRuntimeDirectory to the matching Runtimes\<version>\usr\bin.'
}
$swiftCore = Join-Path $SwiftRuntimeDirectory 'swiftCore.dll'
if ((Get-PeMachine $swiftCore) -ne $machine) { throw "Swift runtime architecture does not match $Architecture." }

if (-not $MsvcRuntimeDirectory) {
    $redist = $env:VCToolsRedistDir
    if (-not $redist) {
        $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
        if (Test-Path -LiteralPath $vswhere -PathType Leaf) {
            $vsInstall = Invoke-Native $vswhere @('-latest', '-products', '*', '-property', 'installationPath')
            if ($vsInstall) {
                $redist = Get-ChildItem -LiteralPath (Join-Path $vsInstall 'VC\Redist\MSVC') -Directory -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -as [version] } |
                    Sort-Object { [version] $_.Name } -Descending |
                    Select-Object -First 1 -ExpandProperty FullName
            }
        }
    }
    if ($redist) {
        $MsvcRuntimeDirectory = Get-ChildItem -LiteralPath (Join-Path $redist $Architecture) -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like 'Microsoft.VC*.CRT' } |
            Select-Object -First 1 -ExpandProperty FullName
    }
}
if (-not $MsvcRuntimeDirectory -or
    -not (Test-Path -LiteralPath (Join-Path $MsvcRuntimeDirectory 'vcruntime140.dll') -PathType Leaf)) {
    throw 'Could not locate the matching redistributable VC++ CRT DLLs. Use a Visual Studio developer shell or specify -MsvcRuntimeDirectory.'
}

$stage = Join-Path ([IO.Path]::GetTempPath()) ('readingpen-win-' + [Guid]::NewGuid().ToString('N'))
$bundle = Join-Path $stage 'ReadingPenConverter'
$scratch = Join-Path $stage 'swift-build'
$templates = Join-Path $bundle 'Resources'
$originalPath = $env:Path
try {
    [void] (New-Item -ItemType Directory -Path $stage)
    $swiftArgs = @('build', '--package-path', $repo, '--scratch-path', $scratch, '-c', 'release')
    if ($SwiftBuildSystem) { $swiftArgs += @('--build-system', $SwiftBuildSystem) }
    Invoke-Native $swift ($swiftArgs + @('--product', 'penconvert'))
    $swiftBin = Invoke-Native $swift ($swiftArgs + @('--show-bin-path')) | Select-Object -Last 1
    $swiftExe = Join-Path $swiftBin 'penconvert.exe'
    if ((Get-PeMachine $swiftExe) -ne $machine) { throw "penconvert.exe architecture does not match $Architecture." }

    Invoke-Native $dotnet @('publish', $Project, '-c', 'Release', '-r', "win-$Architecture",
        '--self-contained', 'true', '-p:DebugType=None', '-o', $bundle)
    $gui = Join-Path $bundle 'ReadingPenConverter.exe'
    if ((Get-PeMachine $gui) -ne $machine) { throw "ReadingPenConverter.exe architecture does not match $Architecture." }
    Copy-Item -LiteralPath $swiftExe -Destination (Join-Path $bundle 'penconvert.exe')
    foreach ($runtime in @($SwiftRuntimeDirectory, $MsvcRuntimeDirectory)) {
        Get-ChildItem -LiteralPath $runtime -File -Filter '*.dll' | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination $bundle
        }
    }
    Copy-Item -LiteralPath (Join-Path $repo 'Sources\CMP3Decoder\LICENSE') -Destination (Join-Path $bundle 'minimp3-LICENSE.txt')
    Copy-Item -LiteralPath (Join-Path $repo 'Sources\CMP3Decoder\UPSTREAM.md') -Destination (Join-Path $bundle 'minimp3-UPSTREAM.md')
    if (-not $SkipTemplates) {
        [void] (New-Item -ItemType Directory -Path $templates)
        Copy-Item -LiteralPath $TemplateBnf -Destination (Join-Path $templates 'target.bnf')
        Copy-Item -LiteralPath $TemplateBnl -Destination (Join-Path $templates 'target.bnl')
    }

    # Validate the shipped CLI without relying on the developer toolchain PATH.
    $env:Path = [Environment]::SystemDirectory + ';' + $env:SystemRoot
    $PSNativeCommandUseErrorActionPreference = $false
    $converter = Join-Path $bundle 'penconvert.exe'
    $usage = & $converter
    $usageStatus = $LASTEXITCODE
    if ($usageStatus -ne 1 -or ($usage -join "`n") -notmatch 'penconvert inspect') {
        throw "The packaged converter could not start (exit $usageStatus)."
    }
    # Keep this script ASCII so Windows PowerShell 5.1 preserves the fixture names.
    $bookTitle = [string][char]0x70b9 + [char]0x8bfb
    $emptyBooks = Join-Path $stage ($bookTitle + [char]0x5305)
    [void] (New-Item -ItemType Directory -Path $emptyBooks)
    $folderJSON = Invoke-Native $converter @('convert-folder', $templates, $emptyBooks) | Out-String
    $folderResult = $folderJSON | ConvertFrom-Json
    if ($folderResult.converted -ne 0 -or $folderResult.alreadyConverted -ne 0 -or $folderResult.skipped.Count -ne 0) {
        throw 'The packaged converter failed to process an empty folder.'
    }

    $fixture = Get-Content -Raw -LiteralPath (Join-Path $repo 'Tests\PenCoreTests\MP3TestFixture.swift')
    $tone = [regex]::Match($fixture, 'base64Encoded: "([A-Za-z0-9+/=]+)"')
    if (-not $tone.Success) { throw 'Could not read the MP3 test fixture.' }
    $toneBytes = [Convert]::FromBase64String($tone.Groups[1].Value)
    [IO.File]::WriteAllBytes((Join-Path $stage 'tone.mp3'), $toneBytes)
    $manifest = Join-Path $stage 'book.json'
    $portable = Join-Path $stage 'book.penpkg'
    $dab = Join-Path $stage 'book.dab'
    $book = @{
        title = $bookTitle
        coverOIDs = @(50001)
        points = @(
            @{ oid = 50001; files = @('tone.mp3') }
            @{ oid = 25001; files = @('tone.mp3', 'tone.mp3'); playback = 'cycle' }
        )
    }
    [IO.File]::WriteAllText($manifest, ($book | ConvertTo-Json -Depth 5 -Compress), [Text.UTF8Encoding]::new($false))
    Invoke-Native $converter @('make-package', $manifest, $portable)

    # Exercise the GUI's UTF-8 stdin queue and JSON Lines protocol with the bundled CLI.
    $consoleEncoding = [Console]::OutputEncoding
    $pipeEncoding = $OutputEncoding
    try {
        $OutputEncoding = [Text.UTF8Encoding]::new($false)
        [Console]::OutputEncoding = $OutputEncoding
        $queue = ConvertTo-Json -InputObject @($portable) -Compress
        $preview = $queue | & $converter 'identify' '--paths-stdin' | Out-String | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0 -or $preview.identification.format -ne 'penpkg') {
            throw 'The packaged converter could not identify the GUI input queue.'
        }
        $events = @($queue | & $converter 'convert-selected' 'dab-v3' $emptyBooks '--paths-stdin' |
            ForEach-Object { $_ | ConvertFrom-Json })
        if ($LASTEXITCODE -ne 0 -or $events.Count -lt 3 -or $events[0].kind -ne 'start' -or
            $events.kind -notcontains 'success' -or $events[-1].kind -ne 'summary' -or
            $events[-1].succeeded -ne 1 -or $events[-1].failed -ne 0 -or
            -not (Test-Path -LiteralPath $events[-1].outputs[0] -PathType Leaf) -or
            -not (Test-Path -LiteralPath $events[-1].logPath -PathType Leaf)) {
            throw 'The packaged converter failed the GUI conversion and log check.'
        }
        # This must also work for -SkipTemplates. G3 uses an embedded prefix.
        $g3Manifest = Join-Path $stage 'g3.json'
        $g3Book = Join-Path $stage 'g3.penpkg'
        $g3Model = @{
            title = $bookTitle
            points = @(
                @{ oid = 71211; files = @('tone.mp3') }
                @{ oid = 71213; files = @('tone.mp3') }
            )
        }
        [IO.File]::WriteAllText($g3Manifest, ($g3Model | ConvertTo-Json -Depth 5 -Compress), [Text.UTF8Encoding]::new($false))
        $null = Invoke-Native $converter @('make-package', $g3Manifest, $g3Book)
        $g3Queue = ConvertTo-Json -InputObject @($g3Book) -Compress
        $g3Events = @($g3Queue | & $converter 'convert-selected' 'babybus-g3' $emptyBooks '--paths-stdin' |
            ForEach-Object { $_ | ConvertFrom-Json })
        if ($LASTEXITCODE -ne 0 -or $g3Events[-1].succeeded -ne 1 -or $g3Events[-1].failed -ne 0) {
            throw 'The packaged converter failed the template-free BabyBus G3 conversion.'
        }
        $g3File = $g3Events[-1].outputs[0]
        $g3 = Invoke-Native $converter @('inspect-package', $g3File) | Out-String | ConvertFrom-Json
        if ($g3.format -ne 'babybus-g3' -or $g3File -notlike "*_114_$($g3.bookID).bnf" -or
            $g3.points.Count -ne 2 -or $g3.points[0].oid -ne 71211 -or $g3.points[1].oid -ne 71213) {
            throw 'The BabyBus G3 package did not preserve the sparse low codes or local book number.'
        }
        # An unreadable neighbor must not abort the GUI queue or be silently
        # ignored. The verified book and receipt belong in a new directory.
        $mixedBooks = Join-Path $stage 'mixed-books'
        $null = New-Item -ItemType Directory -Path $mixedBooks
        $oldFile = Join-Path $mixedBooks 'legacy.BNF'
        [IO.File]::WriteAllBytes($oldFile, [byte[]](1, 2, 3))
        $retry = @($g3Queue | & $converter 'convert-selected' 'babybus-g3' $mixedBooks '--paths-stdin' |
            ForEach-Object { $_ | ConvertFrom-Json })
        if ($LASTEXITCODE -ne 0 -or $retry[-1].succeeded -ne 1 -or $retry[-1].failed -ne 0 -or
            -not $retry[-1].isolated) {
            throw 'The packaged converter could not isolate a book with an unverifiable BNF neighbor.'
        }
        $isolated = $retry[-1].outputs[0]
        if ((Split-Path -Parent (Split-Path -Parent $isolated)) -ne $mixedBooks -or
            (Get-FileHash -LiteralPath $isolated).Hash -ne (Get-FileHash -LiteralPath $g3File).Hash -or
            -not ([IO.File]::ReadAllText("$isolated.conversion.json")).Contains('legacy.BNF') -or
            [BitConverter]::ToString([IO.File]::ReadAllBytes($oldFile)) -ne '01-02-03') {
            throw 'The isolated package, receipt or existing BNF file failed the integrity check.'
        }
    } finally {
        [Console]::OutputEncoding = $consoleEncoding
        $OutputEncoding = $pipeEncoding
    }

    $null = Invoke-Native $converter @('convert-as', $portable, 'dab-v3', $dab, '--source-format', 'penpkg')
    $summary = Invoke-Native $converter @('inspect-package', $dab, '--source-format', 'dab-v3') | Out-String | ConvertFrom-Json
    $bodyPoint = $summary.points | Where-Object oid -EQ 25001
    $dabBytes = [IO.File]::ReadAllBytes($dab)
    if ($dabBytes[0x154] -ne 3 -or [BitConverter]::ToString($dabBytes, 4, 4) -ne 'B5-E3-B6-C1' -or
        $summary.covers[0] -ne 50001 -or $bodyPoint.playback -ne 'cycle' -or $bodyPoint.tracks.Count -ne 2) {
        throw 'The packaged converter failed the GB18030 DAB v3 round trip.'
    }
    $map = Join-Path $stage 'oid-map.json'
    [IO.File]::WriteAllText($map, '{"50001":50002}', [Text.UTF8Encoding]::new($false))
    $mapped = Invoke-Native $converter @('inspect-package', $dab, '--source-format', 'dab-v3', '--oid-map', $map) |
        Out-String | ConvertFrom-Json
    if ($mapped.covers[0] -ne 50002 -or @($mapped.points | Where-Object oid -EQ 50002).Count -ne 1) {
        throw 'The packaged converter could not resolve a remapped cover code.'
    }

    # Model an installed DAS in slot 1 and replace its second body track with a longer clip.
    $installed = Join-Path $stage 'installed.das'
    [Array]::Copy([BitConverter]::GetBytes([uint32]0xfecf), 0, $dabBytes, 0x150, 4)
    [IO.File]::WriteAllBytes($installed, $dabBytes)
    [IO.File]::WriteAllBytes((Join-Path $stage 'longer.mp3'), [byte[]]($toneBytes + $toneBytes))
    $book.points[1].files[1] = 'longer.mp3'
    [IO.File]::WriteAllText($manifest, ($book | ConvertTo-Json -Depth 5 -Compress), [Text.UTF8Encoding]::new($false))
    $replacement = Join-Path $stage 'replacement.penpkg'
    $das = Join-Path $stage 'book.das'
    Invoke-Native $converter @('make-package', $manifest, $replacement)
    $null = Invoke-Native $converter @('convert-as', $replacement, 'das', $das, '--template', $installed)
    $summary = Invoke-Native $converter @('inspect-package', $das, '--source-format', 'das') | Out-String | ConvertFrom-Json
    $bodyPoint = $summary.points | Where-Object oid -EQ 25001
    if ((Get-Item -LiteralPath $das).Length -ne ($dabBytes.Length + $toneBytes.Length) -or
        $summary.covers[0] -ne 50001 -or $bodyPoint.playback -ne 'cycle' -or
        $bodyPoint.tracks.Count -ne 2 -or $bodyPoint.tracks[0] -eq $bodyPoint.tracks[1]) {
        throw 'The packaged converter failed the installed DAS template round trip.'
    }
    $env:Path = $originalPath
    # PowerShell's CI wrapper propagates the last native exit code after this script returns.
    $global:LASTEXITCODE = 0

    [void] (New-Item -ItemType Directory -Path $OutputDirectory -Force)
    $suffix = if ($SkipTemplates) { '-without-templates' } else { '' }
    $archive = Join-Path $OutputDirectory "ReadingPenConverter-windows-$Architecture$suffix.zip"
    Compress-Archive -LiteralPath $bundle -DestinationPath $archive -CompressionLevel Optimal -Force
    Get-FileHash -LiteralPath $archive -Algorithm SHA256
} finally {
    $env:Path = $originalPath
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
}
