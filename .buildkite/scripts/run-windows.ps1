$ErrorActionPreference = "Stop"

$RubySpec = $env:PUMA_BK_RUBY
if (-not $RubySpec) { throw "PUMA_BK_RUBY must be set (3.0, 4.0, ucrt, mswin)" }
$StepKey = if ($env:BUILDKITE_STEP_KEY) { $env:BUILDKITE_STEP_KEY } else { "windows" }
$Variant = if ($env:PUMA_BK_VARIANT) { $env:PUMA_BK_VARIANT } else { "default" }

New-Item -ItemType Directory -Force -Path ".bk-cache\rubies" | Out-Null
New-Item -ItemType Directory -Force -Path ".bk-cache\bundle\$StepKey" | Out-Null
$CacheDir = (Resolve-Path ".bk-cache").Path
$RubyDir = Join-Path $CacheDir "rubies\ruby-$RubySpec"

function Ensure-7z {
  if (Get-Command 7z -ErrorAction SilentlyContinue) { return "7z" }
  $candidates = @(
    "C:\Program Files\7-Zip\7z.exe",
    "C:\ProgramData\chocolatey\bin\7z.exe"
  )
  foreach ($c in $candidates) {
    if (Test-Path $c) { return $c }
  }
  throw "7z.exe not found"
}

$SevenZip = Ensure-7z

# Download & extract Ruby if not cached (or always refresh head/ucrt/mswin if older than 1 day)
$RefreshHead = ($RubySpec -eq "ucrt" -or $RubySpec -eq "mswin")
$RubyExe = Join-Path $RubyDir "bin\ruby.exe"
$NeedDownload = -not (Test-Path $RubyExe)
if (-not $NeedDownload -and $RefreshHead) {
  $Age = (Get-Date) - (Get-Item $RubyExe).LastWriteTime
  if ($Age.TotalHours -gt 24) { $NeedDownload = $true }
}

if ($NeedDownload) {
  Write-Host "--- :ruby: Download Ruby $RubySpec for Windows"
  if (Test-Path $RubyDir) { Remove-Item -Recurse -Force $RubyDir }
  New-Item -ItemType Directory -Force -Path $RubyDir | Out-Null

  switch ($RubySpec) {
    "3.0" {
      $Url = "https://github.com/oneclick/rubyinstaller2/releases/download/RubyInstaller-3.0.7-1/rubyinstaller-3.0.7-1-x64.7z"
      $StripTop = $true
    }
    "4.0" {
      $Url = "https://github.com/oneclick/rubyinstaller2/releases/download/RubyInstaller-4.0.10-1/rubyinstaller-4.0.10-1-x64.7z"
      $StripTop = $true
    }
    "ucrt" {
      $Url = "https://github.com/MSP-Greg/ruby-loco/releases/download/ruby-master/ruby-ucrt.7z"
      $StripTop = $true
    }
    "mswin" {
      $Url = "https://github.com/MSP-Greg/ruby-loco/releases/download/ruby-master/ruby-mswin.7z"
      $StripTop = $true
    }
    default { throw "Unsupported PUMA_BK_RUBY: $RubySpec" }
  }

  $TmpArchive = Join-Path $env:TEMP "ruby-$RubySpec.7z"
  $TmpExtract = Join-Path $env:TEMP "ruby-$RubySpec-extract"
  if (Test-Path $TmpExtract) { Remove-Item -Recurse -Force $TmpExtract }
  New-Item -ItemType Directory -Force -Path $TmpExtract | Out-Null

  curl.exe -fsSL --retry 3 -o $TmpArchive $Url
  if ($LASTEXITCODE -ne 0) { throw "Failed to download $Url" }

  & $SevenZip x $TmpArchive "-o$TmpExtract" -y | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Failed to extract $TmpArchive" }

  $TopDirs = Get-ChildItem -Path $TmpExtract -Directory
  if ($StripTop -and $TopDirs.Count -eq 1 -and (Test-Path (Join-Path $TopDirs[0].FullName "bin\ruby.exe"))) {
    Copy-Item -Path (Join-Path $TopDirs[0].FullName "*") -Destination $RubyDir -Recurse -Force
  } else {
    Copy-Item -Path (Join-Path $TmpExtract "*") -Destination $RubyDir -Recurse -Force
  }
  Remove-Item -Force $TmpArchive
  Remove-Item -Recurse -Force $TmpExtract
}

# Scrub conflicting toolchains (Strawberry Perl / standalone mingw64) from PATH
$CleanPath = ($env:PATH -split ';' | Where-Object {
  $_ -and ($_ -notmatch 'Strawberry') -and ($_ -notmatch '^C:\\mingw(32|64)')
}) -join ';'
$env:PATH = "$RubyDir\bin;$CleanPath"

if ($RubySpec -eq "mswin") {
  Write-Host "--- :wrench: Configure MSVC environment for mswin"
  $VsDevCmd = Get-ChildItem "C:\Program Files\Microsoft Visual Studio\2022\*\Common7\Tools\VsDevCmd.bat" -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $VsDevCmd) { throw "VsDevCmd.bat not found" }
  $cmdOut = cmd.exe /c "`"$($VsDevCmd.FullName)`" -arch=amd64 -host_arch=amd64 >nul && set"
  foreach ($line in $cmdOut) {
    if ($line -match "^([^=]+)=(.*)$") {
      [System.Environment]::SetEnvironmentVariable($matches[1], $matches[2], "Process")
    }
  }
  # Add ruby-mswin's bundled include/lib and vcpkg
  $env:PATH = "$RubyDir\bin;$env:PATH"
  if (Test-Path "$RubyDir\include") { $env:INCLUDE = "$RubyDir\include;$env:INCLUDE" }
  if (Test-Path "$RubyDir\lib")     { $env:LIB     = "$RubyDir\lib;$env:LIB" }
  if (-not (Test-Path "C:\vcpkg\installed\x64-windows\include\ffi.h")) {
    Write-Host "--- :package: Install libffi via vcpkg for mswin"
    & "C:\vcpkg\vcpkg.exe" install libffi:x64-windows
    if ($LASTEXITCODE -ne 0) { throw "vcpkg install libffi failed" }
  }
  if (Test-Path "C:\vcpkg\installed\x64-windows") {
    $env:INCLUDE = "C:\vcpkg\installed\x64-windows\include;$env:INCLUDE"
    $env:LIB = "C:\vcpkg\installed\x64-windows\lib;$env:LIB"
    $env:PATH = "C:\vcpkg\installed\x64-windows\bin;$env:PATH"
  }
} else {
  Write-Host "--- :wrench: Configure MSYS2 environment"
  if ($RubySpec -eq "3.0") {
    $MsysSub = "mingw64"
    $PkgPrefix = "mingw-w64-x86_64"
  } else {
    $MsysSub = "ucrt64"
    $PkgPrefix = "mingw-w64-ucrt-x86_64"
  }
  $env:RI_DEVKIT = "C:\msys64"
  $env:MSYSTEM = $MsysSub.ToUpper()
  $env:PATH = "$RubyDir\bin;C:\msys64\$MsysSub\bin;C:\msys64\usr\bin;$CleanPath"
  $env:PKG_CONFIG_PATH = "C:\msys64\$MsysSub\lib\pkgconfig"

  # Ensure MSYS2 toolchain + libffi + openssl are installed for the selected subsystem (cached + retried)
  if (-not (Test-Path "C:\msys64\$MsysSub\bin\gcc.exe") -or -not (Test-Path "C:\msys64\$MsysSub\lib\pkgconfig\libffi.pc")) {
    Write-Host "--- :package: Install MSYS2 $MsysSub toolchain"
    $PacmanCache = Join-Path $CacheDir "pacman-pkg"
    New-Item -ItemType Directory -Force -Path $PacmanCache | Out-Null
    $PacmanOk = $false
    for ($attempt = 1; $attempt -le 3; $attempt++) {
      & "C:\msys64\usr\bin\pacman.exe" -S --noconfirm --needed --cachedir "$PacmanCache" `
        "$PkgPrefix-gcc" "$PkgPrefix-make" "$PkgPrefix-libffi" "$PkgPrefix-pkgconf" "$PkgPrefix-openssl" make
      if ($LASTEXITCODE -eq 0) {
        $PacmanOk = $true
        break
      }
      Write-Host "pacman attempt $attempt failed (exit $LASTEXITCODE); retrying..."
      Start-Sleep -Seconds 5
    }
    if (-not $PacmanOk) { throw "pacman install failed after 3 attempts" }
  }
}

$env:CI = "true"
$env:PUMA_TEST_DEBUG = "true"
$env:TESTOPTS = "-v"
$env:PUMA_NO_RUBOCOP = "true"
$env:PUMA_MAKE_WARNINGS_INTO_ERRORS = "true"
$env:BUNDLE_PATH = Join-Path $CacheDir "bundle\$StepKey"
if ($Variant -eq "no_ssl") {
  $env:PUMA_DISABLE_SSL = "true"
}

ruby -v
bundle -v

Write-Host "--- :bundler: Bundle install"
if ($RubySpec -eq "3.0") {
  bundle config set --local build.prism --with-cflags="-Wno-incompatible-pointer-types"
}
bundle install --jobs=4 --retry=3
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host "--- :hammer: Compile Puma"
if ($RubySpec -eq "3.0") {
  bundle exec rake compile -- --with-cflags="-Wno-incompatible-pointer-types"
} else {
  bundle exec rake compile
}
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host "+++ :test_tube: Run test suite"
$ParallelCount = if ($env:BUILDKITE_PARALLEL_JOB_COUNT) { [int]$env:BUILDKITE_PARALLEL_JOB_COUNT } else { 1 }
$ParallelIdx = if ($env:BUILDKITE_PARALLEL_JOB) { [int]$env:BUILDKITE_PARALLEL_JOB } else { 0 }
if ($ParallelCount -gt 1) {
  $ShardFiles = ruby -e "idx = $ParallelIdx; cnt = $ParallelCount; files = Dir['test_*.rb', base: 'test'].sort; print files.each_with_index.select { |_, i| i % cnt == idx }.map(&:first).join(File::PATH_SEPARATOR)"
  Write-Host "Running shard $($ParallelIdx + 1)/$ParallelCount"
  ruby test/runner --verbose $ShardFiles
} else {
  ruby test/runner --verbose
}
exit $LASTEXITCODE
