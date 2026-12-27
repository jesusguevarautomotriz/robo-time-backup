<#
.SYNOPSIS
    Creates rsync-time-backup-style snapshots using native PowerShell and Robocopy.

.DESCRIPTION
    The destination must contain backup.marker unless -Initialize is supplied.
    Completed snapshots are timestamped directories. latest is an NTFS junction.
    Unchanged files are hard-linked only after an exact size and UTC timestamp
    comparison, so Robocopy can safely update the new snapshot without changing
    an older snapshot.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string]$Source,

    [Parameter(Mandatory = $true, Position = 1)]
    [ValidateNotNullOrEmpty()]
    [string]$Destination,

    [string]$ExcludeFrom,

    [ValidatePattern('^\d+:\d+(\s+\d+:\d+)*$')]
    [string]$Strategy = '1:1 30:7 365:30',

    [switch]$NoAutoExpire,

    [string[]]$RobocopyFlags = @('/R:3', '/W:5', '/MT:8'),

    [switch]$DryRun,

    [switch]$Initialize,

    [string]$LogPath
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:SnapshotPattern = '^\d{4}-\d{2}-\d{2}-\d{6}$'
$script:InProgressPattern = '^\d{4}-\d{2}-\d{2}-\d{6}\.inprogress$'
$script:DestinationRoot = $null
$script:DryRunEnabled = $DryRun.IsPresent
$script:LockPath = $null
$script:LockStream = $null
$script:LockWriter = $null
$script:ExclusionRules = @()
$script:WhatIfSkipped = $false
$null = @($Source, $Destination, $ExcludeFrom, $Strategy, $NoAutoExpire, $RobocopyFlags, $Initialize, $LogPath)

function Write-Status {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    Write-Information -InformationAction Continue -MessageData $Message
}

function Write-Preview {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Command
    )

    Write-Information -InformationAction Continue -MessageData ("COMMAND: {0}" -f $Command)
}

function ConvertTo-NormalizedFullPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)] [string]$Path)

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $root = [System.IO.Path]::GetPathRoot($fullPath)
    if ($fullPath.Length -gt $root.Length) { return $fullPath.TrimEnd('\') }
    return $root
}

function Test-PathWithinRoot {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Root
    )

    $resolvedPath = ConvertTo-NormalizedFullPath -Path $Path
    $resolvedRoot = ConvertTo-NormalizedFullPath -Path $Root
    return ($resolvedPath -eq $resolvedRoot) -or $resolvedPath.StartsWith($resolvedRoot + '\', [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-PathsOverlap {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)] [string]$First,
        [Parameter(Mandatory = $true)] [string]$Second
    )

    return (Test-PathWithinRoot -Path $First -Root $Second) -or (Test-PathWithinRoot -Path $Second -Root $First)
}

function ConvertTo-ExtendedPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)] [string]$Path)

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if ($fullPath.StartsWith('\\?\', [System.StringComparison]::Ordinal)) {
        return $fullPath
    }
    if ($fullPath.StartsWith('\\', [System.StringComparison]::Ordinal)) {
        return '\\?\UNC\' + $fullPath.Substring(2)
    }
    return '\\?\' + $fullPath
}

function Get-RelativePath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Root
    )

    $fullPath = ConvertTo-NormalizedFullPath -Path $Path
    $fullRoot = (ConvertTo-NormalizedFullPath -Path $Root).TrimEnd('\') + '\'
    if (-not $fullPath.StartsWith($fullRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Path '$Path' is outside root '$Root'."
    }

    return $fullPath.Substring($fullRoot.Length)
}

function Get-SnapshotDirectory {
    [CmdletBinding()]
    [OutputType([object[]])]
    param()

    if (-not (Test-Path -LiteralPath $script:DestinationRoot -PathType Container)) {
        return @()
    }

    return @(Get-ChildItem -LiteralPath $script:DestinationRoot -Directory -Force |
        Where-Object { $_.Name -match $script:SnapshotPattern } |
        Sort-Object Name)
}

function Get-InProgressDirectory {
    [CmdletBinding()]
    [OutputType([object[]])]
    param()

    if (-not (Test-Path -LiteralPath $script:DestinationRoot -PathType Container)) {
        return @()
    }

    return @(Get-ChildItem -LiteralPath $script:DestinationRoot -Directory -Force |
        Where-Object { $_.Name -match $script:InProgressPattern } |
        Sort-Object Name)
}

function Initialize-HardLinkApi {
    [CmdletBinding()]
    param()

    if (-not ('RoboTimeBackup.NativeMethods' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace RoboTimeBackup {
    public static class NativeMethods {
        [StructLayout(LayoutKind.Sequential)]
        public struct BY_HANDLE_FILE_INFORMATION {
            public uint FileAttributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME CreationTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastAccessTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastWriteTime;
            public uint VolumeSerialNumber;
            public uint FileSizeHigh;
            public uint FileSizeLow;
            public uint NumberOfLinks;
            public uint FileIndexHigh;
            public uint FileIndexLow;
        }

        [DllImport("kernel32.dll", EntryPoint = "CreateHardLinkW", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern bool CreateHardLink(string lpFileName, string lpExistingFileName, IntPtr lpSecurityAttributes);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool GetFileInformationByHandle(IntPtr hFile, out BY_HANDLE_FILE_INFORMATION lpFileInformation);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool CloseHandle(IntPtr hObject);
    }
}
'@
    }
}

function Get-HardLinkCount {
    [CmdletBinding()]
    [OutputType([uint32])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $stream = $null
    try {
        $stream = [System.IO.File]::Open((ConvertTo-ExtendedPath -Path $Path), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $information = New-Object RoboTimeBackup.NativeMethods+BY_HANDLE_FILE_INFORMATION
        if (-not [RoboTimeBackup.NativeMethods]::GetFileInformationByHandle($stream.SafeFileHandle.DangerousGetHandle(), [ref]$information)) {
            return [uint32]::MaxValue
        }
        return $information.NumberOfLinks
    }
    catch {
        Write-Verbose ("Could not read hard-link count for '{0}': {1}" -f $Path, $_.Exception.Message)
        return [uint32]::MaxValue
    }
    finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
    }
}

function Get-FileSecurityDescriptor {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)] [string]$Path)

    foreach ($candidate in @($Path, (ConvertTo-ExtendedPath -Path $Path) | Select-Object -Unique)) {
        try { return [string]((Get-Acl -LiteralPath $candidate).Sddl) }
        catch { continue }
    }
    return [string]$null
}

function Test-EquivalentSnapshotFile {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)] [System.IO.FileInfo]$SourceFile,
        [Parameter(Mandatory = $true)] [string]$LatestPath
    )

    try {
        $latestFile = Get-Item -LiteralPath (ConvertTo-ExtendedPath -Path $LatestPath) -Force
        if ($latestFile.Length -ne $SourceFile.Length -or
            $latestFile.LastWriteTimeUtc.Ticks -ne $SourceFile.LastWriteTimeUtc.Ticks -or
            $latestFile.Attributes -ne $SourceFile.Attributes) { return $false }

        $sourceAcl = Get-FileSecurityDescriptor -Path $SourceFile.FullName
        $latestAcl = Get-FileSecurityDescriptor -Path $LatestPath
        if ($null -eq $sourceAcl -or $null -eq $latestAcl) { return $false }
        return $sourceAcl -eq $latestAcl
    }
    catch {
        Write-Verbose ("Could not prove snapshot equivalence for '{0}': {1}" -f $LatestPath, $_.Exception.Message)
        return $false
    }
}

function New-SafeDirectory {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (Test-Path -LiteralPath $Path -PathType Container) {
        return
    }

    if ($script:DryRunEnabled) {
        Write-Preview ("New-Item -ItemType Directory -Path '{0}'" -f $Path)
        return
    }

    if ($PSCmdlet.ShouldProcess($Path, 'Create directory')) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Remove-SafeFile {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }

    if ($script:DryRunEnabled) {
        Write-Preview ("Remove-Item -LiteralPath '{0}'" -f $Path)
        return
    }

    if ($PSCmdlet.ShouldProcess($Path, 'Remove file')) {
        Remove-Item -LiteralPath $Path -Force
    }
}

function Remove-SafeDirectory {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        return
    }

    if ($script:DryRunEnabled) {
        Write-Preview ("Remove-Item -LiteralPath '{0}' -Recurse -Force" -f $Path)
        return
    }

    if ($PSCmdlet.ShouldProcess($Path, 'Remove snapshot directory')) {
        Remove-Item -LiteralPath $Path -Recurse -Force
    }
}

function Get-LatestSnapshotTarget {
    [CmdletBinding()]
    [OutputType([string], [object[]])]
    param()

    $latestPath = Join-Path $script:DestinationRoot 'latest'
    if (-not (Test-Path -LiteralPath $latestPath -PathType Container)) {
        return $null
    }

    try {
        $latestItem = Get-Item -LiteralPath $latestPath -Force
        $target = $latestItem.Target
        if ($null -eq $target -or @($target).Count -eq 0) {
            return $null
        }

        $targetPath = [System.IO.Path]::GetFullPath([string]@($target)[0])
        if (-not (Test-PathWithinRoot -Path $targetPath -Root $script:DestinationRoot)) {
            Write-Warning "latest points outside the destination root; hard-link scaffolding is disabled."
            return $null
        }
        if (-not (Test-Path -LiteralPath (ConvertTo-ExtendedPath -Path $targetPath) -PathType Container)) {
            return $null
        }
        return $targetPath
    }
    catch {
        Write-Warning ("Could not resolve latest: {0}" -f $_.Exception.Message)
        return $null
    }
}

function Invoke-LatestRepair {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()

    $snapshots = @(Get-SnapshotDirectory)
    if ($snapshots.Count -eq 0) {
        return
    }

    $latestTarget = Get-LatestSnapshotTarget
    $newest = $snapshots[-1]
    if ($null -ne $latestTarget -and [System.IO.Path]::GetFullPath($latestTarget).TrimEnd('\') -eq $newest.FullName.TrimEnd('\')) {
        return
    }

    if ($null -ne $latestTarget) {
        try {
            $latestName = (Get-Item -LiteralPath $latestTarget).Name
            if ($latestName -ge $newest.Name) {
                return
            }
        }
        catch {
            Write-Verbose 'latest target metadata could not be read; repairing it.'
        }
    }

    Write-Status ("Repairing latest junction to '{0}'." -f $newest.FullName)
    Set-LatestJunction -SnapshotPath $newest.FullName
}

function Set-LatestJunction {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SnapshotPath
    )

    $latestPath = Join-Path $script:DestinationRoot 'latest'
    if (-not (Test-PathWithinRoot -Path $SnapshotPath -Root $script:DestinationRoot)) {
        throw "Refusing to create latest outside the destination root."
    }

    $command = "cmd.exe /c mklink /J `"$latestPath`" `"$SnapshotPath`""
    Write-Preview $command
    if ($script:DryRunEnabled) {
        return
    }

    if (Test-Path -LiteralPath $latestPath) {
        $removeCommand = "cmd.exe /c rmdir `"$latestPath`""
        Write-Preview $removeCommand
        if ($PSCmdlet.ShouldProcess($latestPath, 'Remove existing latest junction')) {
            & cmd.exe /c rmdir $latestPath | Out-Null
            if ($LASTEXITCODE -ne 0) {
                throw "Could not remove existing latest junction."
            }
        }
    }

    if ($PSCmdlet.ShouldProcess($latestPath, 'Create latest junction')) {
        & cmd.exe /c mklink /J $latestPath $SnapshotPath | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "Could not create latest junction."
        }
    }
}

function Test-DestinationFileSystem {
    [CmdletBinding()]
    param()

    $root = [System.IO.Path]::GetPathRoot($script:DestinationRoot)
    try {
        $drive = New-Object System.IO.DriveInfo($root)
        $format = $drive.DriveFormat
    }
    catch {
        throw "Could not determine the destination filesystem for '$script:DestinationRoot'."
    }

    if ($format -ne 'NTFS') {
        throw "Destination filesystem '$format' does not support the required snapshot hard-link behavior. Use NTFS."
    }
    Write-Status ("Destination filesystem: {0}." -f $format)
}

function Initialize-Destination {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()

    if (-not (Test-Path -LiteralPath $script:DestinationRoot -PathType Container)) {
        if (-not $Initialize) {
            throw "Destination '$script:DestinationRoot' does not exist. Use -Initialize to create it."
        }
        New-SafeDirectory -Path $script:DestinationRoot
    }

    $markerPath = Join-Path $script:DestinationRoot 'backup.marker'
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) {
        if (-not $Initialize) {
            throw "Safety marker '$markerPath' is missing. Use -Initialize to create it."
        }
        if ($script:DryRunEnabled) {
            Write-Preview ("New-Item -ItemType File -Path '{0}'" -f $markerPath)
        }
        elseif ($PSCmdlet.ShouldProcess($markerPath, 'Create backup safety marker')) {
            New-Item -ItemType File -Path $markerPath -Force | Out-Null
        }
    }
}

function Enter-BackupLock {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()

    $script:LockPath = Join-Path $script:DestinationRoot 'backup.lock'
    if (Test-Path -LiteralPath $script:LockPath -PathType Leaf) {
        $lockData = @{}
        try {
            foreach ($line in (Get-Content -LiteralPath $script:LockPath)) {
                if ($line -match '^(PID|StartTimeUtc)=(.*)$') { $lockData[$matches[1]] = $matches[2] }
            }
        }
        catch { throw 'Another backup process acquired the backup lock.' }

        $process = $null
        $lockIsCurrent = $false
        $pidValue = 0
        $startTime = [datetime]::MinValue
        if ($lockData.ContainsKey('PID') -and [int]::TryParse($lockData['PID'], [ref]$pidValue) -and
            $lockData.ContainsKey('StartTimeUtc') -and [datetime]::TryParse($lockData['StartTimeUtc'], [ref]$startTime)) {
            $process = Get-Process -Id $pidValue -ErrorAction SilentlyContinue
            if ($null -ne $process) { $lockIsCurrent = ($process.StartTime.ToUniversalTime().Ticks -eq $startTime.ToUniversalTime().Ticks) }
        }
        if ($lockIsCurrent) { throw "Backup lock is held by process $pidValue ($($process.ProcessName))." }

        Write-Warning 'Removing stale or unverifiable backup lock.'
        Remove-SafeFile -Path $script:LockPath
    }

    if ($script:DryRunEnabled -or $WhatIfPreference) {
        Write-Preview ("Set-Content -LiteralPath '{0}' -Value '{1}'" -f $script:LockPath, $PID)
        return
    }

    try {
        $script:LockStream = [System.IO.File]::Open($script:LockPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $script:LockWriter = New-Object System.IO.StreamWriter($script:LockStream)
        $script:LockWriter.WriteLine(('PID={0}' -f $PID))
        $script:LockWriter.WriteLine(('StartTimeUtc={0}' -f ((Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o'))))
        $script:LockWriter.Flush()
    }
    catch [System.IO.IOException] {
        throw 'Another backup process acquired the backup lock.'
    }
}

function Exit-BackupLock {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()

    if ($null -ne $script:LockWriter) { $script:LockWriter.Dispose(); $script:LockWriter = $null }
    if ($null -ne $script:LockStream) { $script:LockStream.Dispose(); $script:LockStream = $null }
    if ($null -ne $script:LockPath) {
        Remove-SafeFile -Path $script:LockPath
    }
}

function Get-ExclusionArgument {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [string]$Path
    )

    $arguments = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $arguments.ToArray()
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Exclusion file '$Path' does not exist."
    }

    foreach ($line in Get-Content -LiteralPath $Path) {
        $entry = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($entry) -or $entry.StartsWith('#')) {
            continue
        }

        $kind = 'XF'
        if ($entry -match '^(?i)DIR\s*:\s*(.+)$') {
            $kind = 'XD'
            $entry = $matches[1].Trim()
        }
        elseif ($entry -match '^(?i)FILE\s*:\s*(.+)$') {
            $entry = $matches[1].Trim()
        }

        $arguments.Add("/$kind")
        $arguments.Add($entry)
    }
    return $arguments.ToArray()
}

function Get-ExclusionRule {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([string]$Path)

    $rules = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return @()
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Exclusion file '$Path' does not exist."
    }

    foreach ($line in Get-Content -LiteralPath $Path) {
        $entry = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($entry) -or $entry.StartsWith('#')) { continue }
        $kind = 'File'
        if ($entry -match '^(?i)DIR\s*:\s*(.+)$') {
            $kind = 'Directory'; $entry = $matches[1].Trim()
        }
        elseif ($entry -match '^(?i)FILE\s*:\s*(.+)$') {
            $entry = $matches[1].Trim()
        }
        $rules.Add([pscustomobject]@{ Kind = $kind; Pattern = $entry.Replace('/', '\') })
    }
    return $rules.ToArray()
}

function Test-ExcludedRelativePath {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)] [string]$RelativePath,
        [Parameter(Mandatory = $true)] [ValidateSet('File', 'Directory')] [string]$Kind
    )

    $relative = $RelativePath.Replace('/', '\').TrimStart('\')
    $leaf = Split-Path -Leaf $relative
    foreach ($rule in $script:ExclusionRules) {
        if ($rule.Kind -ne $Kind) { continue }
        $pattern = $rule.Pattern.TrimStart('\')
        if ($Kind -eq 'Directory') {
            if ($relative -like $pattern -or $relative -like ($pattern.TrimEnd('\') + '\*') -or $leaf -like $pattern) { return $true }
        }
        elseif ($relative -like $pattern -or $leaf -like $pattern) {
            return $true
        }
    }
    return $false
}

function Get-SafeSourceEntry {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)] [System.IO.DirectoryInfo]$Root)

    $directories = New-Object System.Collections.Generic.List[System.IO.DirectoryInfo]
    $files = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    $pending = New-Object System.Collections.Generic.Stack[System.IO.DirectoryInfo]
    $pending.Push($Root)
    while ($pending.Count -gt 0) {
        $current = $pending.Pop()
        try {
            foreach ($directory in $current.EnumerateDirectories('*', [System.IO.SearchOption]::TopDirectoryOnly)) {
                if (($directory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                $relative = Get-RelativePath -Path $directory.FullName -Root $Root.FullName
                if (Test-ExcludedRelativePath -RelativePath $relative -Kind Directory) { continue }
                $directories.Add($directory)
                $pending.Push($directory)
            }
        }
        catch [System.UnauthorizedAccessException] { Write-Warning "Cannot enumerate directory '$($current.FullName)'; skipping it." }
        try {
            foreach ($file in $current.EnumerateFiles('*', [System.IO.SearchOption]::TopDirectoryOnly)) {
                if (($file.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                $relative = Get-RelativePath -Path $file.FullName -Root $Root.FullName
                if (-not (Test-ExcludedRelativePath -RelativePath $relative -Kind File)) { $files.Add($file) }
            }
        }
        catch [System.UnauthorizedAccessException] { Write-Warning "Cannot enumerate files in '$($current.FullName)'; skipping them." }
    }
    [pscustomobject]@{ Files = $files.ToArray(); Directories = $directories.ToArray() }
}

function Get-SafeFile {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)] [System.IO.DirectoryInfo]$Root)

    $files = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    $pending = New-Object System.Collections.Generic.Stack[System.IO.DirectoryInfo]
    $pending.Push($Root)
    while ($pending.Count -gt 0) {
        $current = $pending.Pop()
        try {
            foreach ($directory in $current.EnumerateDirectories('*', [System.IO.SearchOption]::TopDirectoryOnly)) {
                if (($directory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) { $pending.Push($directory) }
            }
        }
        catch [System.UnauthorizedAccessException] { Write-Warning "Cannot enumerate directory '$($current.FullName)'; skipping it." }
        try {
            foreach ($file in $current.EnumerateFiles('*', [System.IO.SearchOption]::TopDirectoryOnly)) {
                if (($file.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) { $files.Add($file) }
            }
        }
        catch [System.UnauthorizedAccessException] { Write-Warning "Cannot enumerate files in '$($current.FullName)'; skipping them." }
    }
    return $files.ToArray()
}

function Get-SafeDirectory {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)] [System.IO.DirectoryInfo]$Root)

    $directories = New-Object System.Collections.Generic.List[System.IO.DirectoryInfo]
    $pending = New-Object System.Collections.Generic.Stack[System.IO.DirectoryInfo]
    $pending.Push($Root)
    while ($pending.Count -gt 0) {
        $current = $pending.Pop()
        try {
            foreach ($directory in $current.EnumerateDirectories('*', [System.IO.SearchOption]::TopDirectoryOnly)) {
                if (($directory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                $directories.Add($directory)
                $pending.Push($directory)
            }
        }
        catch [System.UnauthorizedAccessException] { Write-Warning "Cannot enumerate directory '$($current.FullName)'; skipping it." }
    }
    return $directories.ToArray()
}

function Invoke-HardLinkScaffolding {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ActivePath,

        [string]$LatestPath
    )

    if ([string]::IsNullOrWhiteSpace($LatestPath)) {
        Write-Status 'No valid latest snapshot found; skipping hard-link scaffolding.'
        return
    }

    Initialize-HardLinkApi
    $sourceRoot = New-Object System.IO.DirectoryInfo((ConvertTo-ExtendedPath -Path $Source))
    $entries = Get-SafeSourceEntry -Root $sourceRoot
    foreach ($sourceFile in $entries.Files) {
        $relative = Get-RelativePath -Path $sourceFile.FullName -Root $sourceRoot.FullName
        $latestFilePath = Join-Path (ConvertTo-ExtendedPath -Path $LatestPath) $relative
        $activeFilePath = Join-Path (ConvertTo-ExtendedPath -Path $ActivePath) $relative

        if (Test-Path -LiteralPath $activeFilePath) {
            continue
        }

        $parent = Split-Path -Parent $activeFilePath
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
            New-SafeDirectory -Path $parent
        }

        if (-not (Test-Path -LiteralPath $latestFilePath -PathType Leaf)) {
            continue
        }

        if (-not (Test-EquivalentSnapshotFile -SourceFile $sourceFile -LatestPath $latestFilePath)) {
            continue
        }
        if ((Get-HardLinkCount -Path $latestFilePath) -ge 1020) {
            Write-Verbose ("Skipping hard link at link limit: {0}" -f $relative)
            continue
        }

        $command = "CreateHardLinkW `"$activeFilePath`" `"$latestFilePath`""
        Write-Preview $command
        if ($script:DryRunEnabled) {
            continue
        }
        if ($PSCmdlet.ShouldProcess($activeFilePath, "Create hard link to '$latestFilePath'")) {
            if (-not [RoboTimeBackup.NativeMethods]::CreateHardLink((ConvertTo-ExtendedPath -Path $activeFilePath), (ConvertTo-ExtendedPath -Path $latestFilePath), [IntPtr]::Zero)) {
                $errorCode = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
                Write-Verbose ("Could not hard-link '{0}' (Win32 error {1}); Robocopy will copy it." -f $relative, $errorCode)
            }
        }
    }

    foreach ($sourceDirectory in $entries.Directories) {
        $relativeDirectory = Get-RelativePath -Path $sourceDirectory.FullName -Root $sourceRoot.FullName
        New-SafeDirectory -Path (Join-Path (ConvertTo-ExtendedPath -Path $ActivePath) $relativeDirectory)
    }
}

function Invoke-ResumeScrub {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ActivePath
    )

    if (-not (Test-Path -LiteralPath $ActivePath -PathType Container)) {
        return
    }

    $sourceRoot = New-Object System.IO.DirectoryInfo((ConvertTo-ExtendedPath -Path $Source))
    $activeRoot = New-Object System.IO.DirectoryInfo((ConvertTo-ExtendedPath -Path $ActivePath))
    foreach ($activeFile in (Get-SafeFile -Root $activeRoot)) {
        $relative = Get-RelativePath -Path $activeFile.FullName -Root $activeRoot.FullName
        if (Test-ExcludedRelativePath -RelativePath $relative -Kind File) {
            Remove-SafeFile -Path $activeFile.FullName
            continue
        }
        $sourceFilePath = Join-Path $sourceRoot.FullName $relative
        $remove = $true
        if (Test-Path -LiteralPath $sourceFilePath -PathType Leaf) {
            $sourceFile = Get-Item -LiteralPath (ConvertTo-ExtendedPath -Path $sourceFilePath) -Force
            $remove = ($activeFile.Length -ne $sourceFile.Length -or $activeFile.LastWriteTimeUtc.Ticks -ne $sourceFile.LastWriteTimeUtc.Ticks)
        }
        if ($remove) {
            Write-Status ("Removing incomplete or obsolete resumed file '{0}'." -f $relative)
            Remove-SafeFile -Path $activeFile.FullName
        }
    }
    foreach ($activeDirectory in (Get-SafeDirectory -Root $activeRoot) | Sort-Object { $_.FullName.Length } -Descending) {
        $relativeDirectory = Get-RelativePath -Path $activeDirectory.FullName -Root $activeRoot.FullName
        if (Test-ExcludedRelativePath -RelativePath $relativeDirectory -Kind Directory) {
            Remove-SafeDirectory -Path $activeDirectory.FullName
        }
    }
}

function ConvertTo-RobocopyArgument {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Value
    )

    if ($Value -match '^/') {
        return $Value
    }
    $escaped = $Value -replace '"', '\"'
    $trailing = 0
    for ($index = $escaped.Length - 1; $index -ge 0 -and $escaped[$index] -eq '\'; $index--) { $trailing++ }
    if ($trailing -gt 0) { $escaped = $escaped.Substring(0, $escaped.Length - $trailing) + (('\' * ($trailing * 2)) -join '') }
    return '"{0}"' -f $escaped
}

function Invoke-RobocopySync {
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([int])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ActivePath
    )

    $arguments = New-Object System.Collections.Generic.List[string]
    $arguments.Add($Source)
    $arguments.Add($ActivePath)
    foreach ($flag in @('/E', '/COPY:DAT', '/DCOPY:T', '/XC', '/XN', '/XO') + $RobocopyFlags) {
        $arguments.Add($flag)
    }
    foreach ($exclusion in @(Get-ExclusionArgument -Path $ExcludeFrom)) {
        $arguments.Add($exclusion)
    }
    if ($DryRun) {
        $arguments.Add('/L')
    }

    $logFile = $null
    if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
        if (-not $DryRun) {
            New-SafeDirectory -Path $LogPath
        }
        $logFile = Join-Path $LogPath ((Get-Date).ToString('yyyy-MM-dd-HHmmss') + '.robocopy.log')
        if ((Test-Path -LiteralPath $LogPath -PathType Container) -or -not $DryRun) {
            $arguments.Add('/LOG:"' + $logFile + '"')
        }
    }

    $commandLine = 'robocopy.exe ' + (($arguments | ForEach-Object { ConvertTo-RobocopyArgument -Value $_ }) -join ' ')
    Write-Preview $commandLine
    if (-not $PSCmdlet.ShouldProcess("$Source -> $ActivePath", 'Run Robocopy')) {
        $script:WhatIfSkipped = $true
        return 0
    }
    $process = Start-Process -FilePath 'robocopy.exe' -ArgumentList (($arguments | ForEach-Object { ConvertTo-RobocopyArgument -Value $_ }) -join ' ') -Wait -PassThru -NoNewWindow
    Write-Status ("Robocopy exit code: {0}." -f $process.ExitCode)
    return $process.ExitCode
}

function Test-RobocopyFlag {
    [CmdletBinding()]
    param()

    $blocked = @('/MOV', '/MOVE', '/PURGE', '/MIR')
    foreach ($flag in $RobocopyFlags) {
        $name = ($flag -split ':', 2)[0].ToUpperInvariant()
        if ($blocked -contains $name) {
            throw "Robocopy flag '$flag' is not allowed because it can delete or move source/destination data."
        }
    }
}

function Remove-OldestSnapshot {
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([bool])]
    param()

    $snapshots = @(Get-SnapshotDirectory)
    $latestTarget = Get-LatestSnapshotTarget
    $candidates = @($snapshots | Where-Object {
        $null -eq $latestTarget -or $_.FullName.TrimEnd('\') -ne $latestTarget.TrimEnd('\')
    })
    if ($candidates.Count -eq 0) {
        return $false
    }

    $oldest = $candidates[0]
    Write-Status ("Removing oldest snapshot to recover space: {0}" -f $oldest.FullName)
    Remove-SafeDirectory -Path $oldest.FullName
    return $true
}

function Get-RetentionRule {
    [CmdletBinding()]
    [OutputType([object[]])]
    param()

    return @($Strategy -split '\s+' | ForEach-Object {
        $parts = $_ -split ':'
        [pscustomobject]@{ AgeDays = [int]$parts[0]; IntervalDays = [int]$parts[1] }
    } | Sort-Object AgeDays -Descending)
}

function Invoke-RetentionPruning {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()

    $snapshots = @(Get-SnapshotDirectory)
    if ($snapshots.Count -lt 2) {
        return
    }

    $latestTarget = Get-LatestSnapshotTarget
    $rules = @(Get-RetentionRule)
    $now = Get-Date
    $lastKept = $null
    foreach ($snapshot in $snapshots) {
        if ($null -ne $latestTarget -and $snapshot.FullName.TrimEnd('\') -eq $latestTarget.TrimEnd('\')) {
            $lastKept = $snapshot
            continue
        }

        $ageDays = ($now - [datetime]::ParseExact($snapshot.Name, 'yyyy-MM-dd-HHmmss', $null)).TotalDays
        $keep = ($ageDays -lt 1)
        if (-not $keep) {
            $rule = $rules | Where-Object { $ageDays -ge $_.AgeDays } | Select-Object -First 1
            if ($null -eq $rule) {
                $keep = $true
            }
            elseif ($null -eq $lastKept) {
                $keep = $true
            }
            else {
                $lastKeptAge = [datetime]::ParseExact($lastKept.Name, 'yyyy-MM-dd-HHmmss', $null)
                $keep = (([datetime]::ParseExact($snapshot.Name, 'yyyy-MM-dd-HHmmss', $null).Date - $lastKeptAge.Date).TotalDays -ge $rule.IntervalDays)
            }
        }

        if ($keep) {
            $lastKept = $snapshot
        }
        else {
            Remove-SafeDirectory -Path $snapshot.FullName
        }
    }
}

function Start-Backup {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()

    $script:DestinationRoot = ConvertTo-NormalizedFullPath -Path $Destination
    $sourceInfo = New-Object System.IO.DirectoryInfo($Source)
    if (-not $sourceInfo.Exists) {
        throw "Source '$Source' does not exist."
    }

    if ([string]::IsNullOrWhiteSpace($LogPath)) {
        $LogPath = Join-Path $script:DestinationRoot 'logs'
    }

    $sourcePath = ConvertTo-NormalizedFullPath -Path $sourceInfo.FullName
    if (Test-PathsOverlap -First $sourcePath -Second $script:DestinationRoot) {
        throw "Source '$sourcePath' and destination '$script:DestinationRoot' overlap. Choose separate directory trees."
    }
    Test-RobocopyFlag
    $script:ExclusionRules = @(Get-ExclusionRule -Path $ExcludeFrom)

    Initialize-Destination
    Test-DestinationFileSystem
    Enter-BackupLock
    try {
        Invoke-LatestRepair
        $inProgress = @(Get-InProgressDirectory)
        if ($inProgress.Count -gt 1) {
            Write-Warning 'Multiple .inprogress directories found; reusing the newest one.'
        }
        if ($inProgress.Count -gt 0) {
            $activeDirectory = $inProgress[-1]
            Write-Status ("Resuming snapshot '{0}'." -f $activeDirectory.FullName)
            Invoke-ResumeScrub -ActivePath $activeDirectory.FullName
        }
        else {
            $candidateTime = Get-Date
            do {
                $name = $candidateTime.ToString('yyyy-MM-dd-HHmmss') + '.inprogress'
                $candidateTime = $candidateTime.AddSeconds(1)
            } while (Test-Path -LiteralPath (Join-Path $script:DestinationRoot $name))
            $activeDirectory = New-Object System.IO.DirectoryInfo( (Join-Path $script:DestinationRoot $name) )
            New-SafeDirectory -Path $activeDirectory.FullName
        }

        $latestPath = Get-LatestSnapshotTarget
        Invoke-HardLinkScaffolding -ActivePath $activeDirectory.FullName -LatestPath $latestPath
        Invoke-ResumeScrub -ActivePath $activeDirectory.FullName

        $retry = $true
        while ($retry) {
            $retry = $false
            $exitCode = Invoke-RobocopySync -ActivePath $activeDirectory.FullName
            if ($exitCode -ge 8) {
                $logFiles = @()
                if (Test-Path -LiteralPath $LogPath -PathType Container) {
                    $logFiles = @(Get-ChildItem -LiteralPath $LogPath -Filter '*.robocopy.log' | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
                }
                $diskFull = $false
                if ($logFiles.Count -gt 0) {
                    $diskFull = (Get-Content -LiteralPath $logFiles[0].FullName -Raw) -match '(?i)(error\s*112|not enough space|disk full)'
                }
                if ($diskFull -and -not $NoAutoExpire -and (Remove-OldestSnapshot)) {
                    $retry = $true
                    continue
                }
                throw "Robocopy failed with exit code $exitCode. The .inprogress directory was preserved for resume."
            }
            if ($script:WhatIfSkipped) {
                Write-Status 'WhatIf complete; no snapshot was promoted.'
                return
            }
        }

        if ($script:DryRunEnabled) {
            Write-Status 'Dry run complete; no snapshot was promoted.'
            return
        }

        $completedPath = Join-Path $script:DestinationRoot ($activeDirectory.Name -replace '\.inprogress$','')
        if (Test-Path -LiteralPath $completedPath) {
            throw "Cannot promote snapshot because '$completedPath' already exists."
        }
        if ($PSCmdlet.ShouldProcess($activeDirectory.FullName, "Promote snapshot to '$completedPath'")) {
            Rename-Item -LiteralPath $activeDirectory.FullName -NewName ([System.IO.Path]::GetFileName($completedPath))
            Set-LatestJunction -SnapshotPath $completedPath
            Invoke-RetentionPruning
        }
        Write-Status ("Backup completed: {0}" -f $completedPath)
    }
    finally {
        Exit-BackupLock
    }
}

try {
    Start-Backup
}
catch {
    Write-Error $_
    exit 1
}
