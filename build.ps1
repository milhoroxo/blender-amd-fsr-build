$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$blenderRevision = '1496fcf636a4f164c10ea948eda6e8f41e07e4d6'
$patchRevision = 'b1b0470b9b4639a639354e0fe0f363013efa724e'
$fidelityFxRevision = '7539ae8b6568ad29ed78a753404351daf3b5cca7'
$rocmArchive = 'rocm_sdk_core-7.2.1-py3-none-win_amd64.whl'
$rocmHash = 'F68989D48DF71CBFC3CB68BF705DC37C0F56E9666FEDDB59A1A0F5FF7539FE1C'

$drive = Get-PSDrive -PSProvider FileSystem |
    Where-Object Root -Match '^[A-Z]:\\$' |
    Sort-Object Free -Descending |
    Select-Object -First 1
$work = Join-Path $drive.Root "blender-fsr-$env:GITHUB_RUN_ID-$env:GITHUB_RUN_ATTEMPT"
New-Item -ItemType Directory -Path $work | Out-Null
$source = Join-Path $work 'source'
$fidelityFxRepo = Join-Path $work 'FidelityFX-SDK'
$build = Join-Path $work 'build'
$install = Join-Path $work 'portable-build'
$fidelityFx = Join-Path $fidelityFxRepo 'Kits\FidelityFX'
$hip = Join-Path $work '_rocm_sdk_core'

function Show-DiskSpace {
    $space = Get-PSDrive -Name $drive.Name
    Write-Host ('Free space on {0} is {1:N1} GiB' -f $space.Root, ($space.Free / 1GB))
}

function Remove-LfsObjectCache([string]$path) {
    if (Test-Path -LiteralPath $path -PathType Container) {
        $target = (Resolve-Path -LiteralPath $path).ProviderPath
        $root = (Resolve-Path -LiteralPath $work).ProviderPath.TrimEnd('\') + '\'
        if (-not $target.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) -or
            -not $target.EndsWith('\lfs\objects', [StringComparison]::OrdinalIgnoreCase)) {
            throw "Unexpected Git LFS cache location $target"
        }
        Remove-Item -LiteralPath $target -Recurse -Force
    }
}

Show-DiskSpace
Write-Host '::group::Check out Blender and hydrate release dependencies'
$env:GIT_LFS_SKIP_SMUDGE = '1'
git init $source
git -C $source config core.longpaths true
git -C $source config core.autocrlf false
git -C $source remote add origin https://github.com/blender/blender.git
git -C $source fetch --depth 1 origin $blenderRevision
git -C $source checkout --detach FETCH_HEAD
git -C $source -c submodule.lib/windows_x64.update=checkout submodule update --init --depth 1 -- lib/windows_x64
Remove-Item Env:GIT_LFS_SKIP_SMUDGE

git -C $source -c lfs.url=https://projects.blender.org/blender/blender.git/info/lfs lfs pull --include='assets/**,release/**,scripts/**,doc/**'
Remove-LfsObjectCache (Join-Path $source '.git\lfs\objects')
$libraries = Join-Path $source 'lib\windows_x64'
git -C $libraries lfs pull --exclude='llvm/debug/**,**/*.pdb'
if ((Get-Item -LiteralPath (Join-Path $libraries 'zstd\lib\zstd_static.lib')).Length -lt 1024) {
    throw 'Git LFS did not check out the Windows release libraries'
}
Remove-LfsObjectCache (Join-Path $source '.git\modules\lib\windows_x64\lfs\objects')

$upstreamPatch = Join-Path $work 'blender-5.3-amd-fsr.patch'
curl.exe -fsSL --retry 3 "https://raw.githubusercontent.com/tambau/blender-cycles-amd-fsr/$patchRevision/blender-5.3-amd-fsr.patch" -o $upstreamPatch
[IO.File]::WriteAllText($upstreamPatch, [IO.File]::ReadAllText($upstreamPatch).Replace("`r`n", "`n"))
git -C $source apply --check $upstreamPatch
git -C $source apply $upstreamPatch
$interopPatch = Join-Path $PSScriptRoot 'hip-interop.patch'
git -C $source apply --ignore-space-change --check $interopPatch
git -C $source apply --ignore-space-change $interopPatch
Show-DiskSpace
Write-Host '::endgroup::'

Write-Host '::group::Set up AMD FidelityFX and the HIP compiler'
git -c core.longpaths=true clone --depth 1 --branch v2.4.0 https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK.git $fidelityFxRepo
if ((git -C $fidelityFxRepo rev-parse HEAD) -ne $fidelityFxRevision) {
    throw 'Unexpected FidelityFX SDK revision'
}
$wheel = Join-Path $work $rocmArchive
curl.exe -fsSL --retry 3 "https://repo.radeon.com/rocm/windows/rocm-rel-7.2.1/$rocmArchive" -o $wheel
if ((Get-FileHash -LiteralPath $wheel).Hash -ne $rocmHash) {
    throw 'Unexpected ROCm archive checksum'
}
tar.exe -xf $wheel -C $work _rocm_sdk_core
Remove-Item -LiteralPath $wheel
$env:HIP_PATH = $hip
& (Join-Path $hip 'bin\hipcc.exe') --version
Show-DiskSpace
Write-Host '::endgroup::'

$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs = & $vswhere -latest -version '[17.0,18.0)' -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vs) { throw 'The runner has no Visual Studio 2022 C++ toolchain' }
Import-Module (Join-Path $vs 'Common7\Tools\Microsoft.VisualStudio.DevShell.dll')
Enter-VsDevShell -VsInstallPath $vs -SkipAutomaticLocation -DevCmdArguments '-arch=x64 -host_arch=x64 -vcvars_ver=14.44'
if ($env:VCToolsVersion -notlike '14.44.*') {
    throw "Expected MSVC 14.44, found $env:VCToolsVersion"
}
Write-Host "Using MSVC $env:VCToolsVersion with ROCm 7.2.1"

Write-Host '::group::Configure Blender'
cmake -S $source -B $build -G Ninja `
    -DCMAKE_BUILD_TYPE=Release "-DCMAKE_INSTALL_PREFIX=$install" `
    -DWITH_UNITY_BUILD=ON -DWITH_WINDOWS_RELEASE_PDB=OFF `
    -DNINJA_MAX_NUM_PARALLEL_COMPILE_HEAVY_JOBS=2 `
    -DWITH_CYCLES_DEVICE_CUDA=OFF -DWITH_CYCLES_DEVICE_OPTIX=OFF `
    -DWITH_CYCLES_DEVICE_HIP=ON -DWITH_CYCLES_DEVICE_HIPRT=ON `
    -DWITH_CYCLES_HIP_BINARIES=ON -DCYCLES_HIP_BINARIES_ARCH=gfx1200 `
    "-DHIP_ROOT_DIR=$hip" -DWITH_FSR=ON "-DFSR_SDK_DIR=$fidelityFx"
Write-Host '::endgroup::'

$env:NINJA_STATUS = '[%f/%t %e s] '
Write-Host '::group::Compile HIP and HIP-RT kernels for gfx1200'
cmake --build $build --target cycles_kernel_hip cycles_kernel_hiprt --parallel 2
Write-Host '::endgroup::'
cmake --build $build --parallel 4
Show-DiskSpace
cmake --install $build --config Release
foreach ($component in 'loader', 'denoiser', 'upscaler') {
    Copy-Item -LiteralPath (Join-Path $fidelityFx "signedbin\amd_fidelityfx_${component}_dx12.dll") -Destination $install
}

$blender = Join-Path $install 'blender.exe'
& $blender --version
& $blender --background --factory-startup --python-exit-code 7 --python-expr "import _cycles; assert _cycles.with_fsr; print('AMD FSR compiled into Cycles')"
foreach ($kernel in 'kernel_gfx1200.fatbin.zst', 'kernel_rt_gfx1200.hipfb.zst') {
    if (-not (Get-ChildItem -LiteralPath $install -Filter $kernel -File -Recurse | Select-Object -First 1)) {
        throw "Missing Cycles kernel $kernel"
    }
}
"FSR_INSTALL=$install" | Add-Content -LiteralPath $env:GITHUB_ENV -Encoding utf8
Show-DiskSpace
