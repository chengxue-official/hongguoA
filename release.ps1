<#
  红果TV 发版脚本（EdgeOne Pages 版，替代已作废的 wrangler deploy）

  做的事：
    1. 从 HougTime/app/build.gradle.kts 读 versionCode / versionName
    2. 调 gradlew assembleDebug 构建 APK 两次（-PabiTarget=32 / =64）
    3. 【metasec】64 位包在发布前注入 metasec 签名栈（32 位包跳过）：
       - 把 metasec_ms.bin（官方 classes4.dex）作为 APK 根目录下一个连续编号的
         classesN.dex 写入（InMemoryDexClassLoader 回退是禁用的，必须走根 dex 加载）
       - 把 libmetasec_ml.so 写入 lib/arm64-v8a/
       - 注入后必须 zipalign -f -p 4，再 apksigner sign（v1/v2/v3 全开）
       - 自检：apksigner verify --verbose 必须 PASS 且 v1/v2/v3 全 true；
         包内必须看到注入的 classesN.dex 与 lib/arm64-v8a/libmetasec_ml.so；
         任一失败立刻中止并打印原因，绝不产出坏包
       - 32 位包不注入：官方只提供 arm64-v8a 的 so，32 位包保持现状（gradle 签名）
    4. 分别拷到 <OutDir>/hongguo-<versionName>.apk（32 位）与
       <OutDir>/hongguo-<versionName>-arm64.apk（64 位），删掉其它旧包
    5. 按两个【最终签名后】文件计算 SHA-256，生成 update.json（v2 schema）
    6. 可选 -Push：git add/commit/push（EdgeOne Pages 的 Git 集成会自动部署）

  metasec 资产查找顺序（arm64 注入用，找到即用并打印来源）：
    1. -MetasecAssetDir 指定目录（直接放 metasec_ms.bin + libmetasec_ml.so，
       或按 src/main 布局 assets\metasec\metasec_ms.bin + jniLibs\arm64-v8a\libmetasec_ml.so）
    2. 主链 $AppDir\app\src\main（App 源码并入 metasec 后自动生效）
    3. 回退 D:\hongguo\HougTime-apitest\app\src\main（已跑通的移植副本，只读）
    都找不到：arm64 直接中止并给出明确提示（不许产出缺 metasec 的坏包）；
    仅紧急发版可用 -AllowNoMetasec 显式跳过（打警告，包内无 metasec）。

  用法：
    .\release.ps1                                  # 构建并生成 update.json
    .\release.ps1 -Notes "修复xxx"                 # 指定更新说明
    .\release.ps1 -Push                            # 顺便提交推送
    .\release.ps1 -Mirrors "https://a/update.json,https://b/update.json" -LogApi "https://a/api/log"
    .\release.ps1 -OutDir D:\somewhere\out         # dry-run：产物写到别处，不碰 public/，禁 -Push
    .\release.ps1 -Keystore xx.keystore -KsAlias yy -KsPass zz -KeyPass zz   # 换正式签名

  说明：
    - 不传 -Notes 时沿用现有 update.json 的 notes（避免重跑一次把更新说明清空）
    - 不传 -Mirrors / -LogApi 时沿用现有 update.json 的值
    - -OutDir 不是 public\ 时视为 dry-run：不做 git 旧包清理，-Push 会被拒绝
    - 签名默认沿用 debug keystore（与既有发布包同一把钥匙，保证覆盖安装兼容）；
      换钥匙前先想清楚 OTA 覆盖安装会 INSTALL_FAILED_UPDATE_INCOMPATIBLE
    - 首次接入 EdgeOne：先 edgeone pages deploy（或连 Git 仓库），把项目默认域名填进
      UpdateChecker.NEW_HOST 与本脚本的 -LogApi，再发版
#>
param(
    [string]$Notes = "",
    [string]$Mirrors = "",
    [string]$LogApi = "",
    [string]$AppDir = "",
    [switch]$Push,
    [string]$OutDir = "",
    [string]$MetasecAssetDir = "",
    [switch]$AllowNoMetasec,
    [string]$Keystore = "",
    [string]$KsAlias = "androiddebugkey",
    [string]$KsPass  = "android",
    [string]$KeyPass = "android"
)

$ErrorActionPreference = 'Stop'
$releaseDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $AppDir) { $AppDir = Join-Path (Split-Path -Parent $releaseDir) 'HougTime' }
$AppDir = (Resolve-Path $AppDir).Path
$publicDir = Join-Path $releaseDir 'public'
if ($OutDir) { $outDir = [System.IO.Path]::GetFullPath($OutDir) } else { $outDir = $publicDir }
$isDryRun = ($outDir -ne $publicDir)
$manifest = Join-Path $outDir 'update.json'

# ---------- 工具链 ----------
$bt        = 'D:\dev\tools\android-sdk\build-tools\36.0.0'
$java      = 'D:\dev\tools\jdk-21\bin\java.exe'
$py        = 'C:\Users\Administrator\AppData\Local\Programs\Python\Python313\python.exe'
if (-not $env:JAVA_HOME)    { $env:JAVA_HOME    = 'D:\dev\tools\jdk-21' }
if (-not $env:ANDROID_HOME) { $env:ANDROID_HOME = 'D:\dev\tools\android-sdk' }
$zipalign  = Join-Path $bt 'zipalign.exe'
$apksigner = Join-Path $bt 'lib\apksigner.jar'
$msSoEntry = 'lib/arm64-v8a/libmetasec_ml.so'
foreach ($t in @($java, $zipalign, $apksigner, $py)) {
    if (-not (Test-Path -LiteralPath $t)) { throw "缺少构建工具: $t" }
}
if (-not $Keystore) { $Keystore = Join-Path $env:USERPROFILE '.android\debug.keystore' }
if (-not (Test-Path -LiteralPath $Keystore)) { throw "签名 keystore 不存在: $Keystore（用 -Keystore 指定）" }

# 捕获外部命令输出的统一入口：PS5 下 $ErrorActionPreference='Stop' 遇 native stderr
# 会抛 NativeCommandError，这里临时降到 Continue 只收集文本。
function Invoke-Native {
    param([scriptblock]$Cmd)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { return @(& $Cmd 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $prev }
}

function Get-ApkCertDigest {
    param([string]$Apk)
    $lines = Invoke-Native { & $java -jar $apksigner verify --print-certs $Apk }
    if ($LASTEXITCODE -ne 0) { return "" }
    $m = [regex]::Match(($lines -join "`n"), 'certificate SHA-256 digest:\s*([0-9a-fA-F]{64})')
    if ($m.Success) { return $m.Groups[1].Value.ToLowerInvariant() }
    return ""
}

# 签名 + 全套自检（verify PASS、v1/v2/v3 全 true、包内必须出现注入的 dex 与 so）
function Publish-Arm64 {
    param(
        [string]$RawApk,      # gradle 产物（debug 签名，注入会破坏旧签名）
        [string]$SignedOut,   # 最终签名产物路径
        [string]$DexFile,     # metasec_ms.bin（官方 classes4.dex）
        [string]$SoFile,      # libmetasec_ml.so（官方 arm64-v8a）
        [string]$PyInject     # 注入脚本路径
    )
    $injApk   = Join-Path $workDir 'metasec-injected.apk'
    $alignApk = Join-Path $workDir 'metasec-aligned.apk'

    # 1) 注入 dex + so，顺带剥掉旧签名（META-INF/MANIFEST.MF、*.SF、*.RSA/DSA/EC）。
    #    重写 zip 会自然丢掉旧 v2/v3 签名块；v1 文件必须显式剥。
    $injLines = Invoke-Native { & $py $PyInject inject $RawApk $DexFile $SoFile $injApk }
    Write-Host ($injLines -join "`n")
    if ($LASTEXITCODE -ne 0) { throw "metasec 注入失败（python exit $LASTEXITCODE）`n$($injLines -join "`n")" }
    $injDex = [regex]::Match(($injLines -join "`n"), '^INJECTED_DEX (\S+)').Groups[1].Value
    if (-not $injDex) { throw "注入脚本未报告注入的 dex 名，中止" }

    # 2) 对齐（.so 页对齐 + 全部未压缩条目 4 字节对齐），再校验一次
    Invoke-Native { & $zipalign -f -p 4 $injApk $alignApk } | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "zipalign -f -p 4 失败（exit $LASTEXITCODE）" }
    Invoke-Native { & $zipalign -c -p 4 $alignApk } | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "zipalign -c -p 4 校验失败（exit $LASTEXITCODE）" }

    # 3) 签名：v1/v2/v3 全开
    $signLines = Invoke-Native { & $java -jar $apksigner sign --ks $Keystore --ks-pass "pass:$KsPass" --ks-key-alias $KsAlias --key-pass "pass:$KeyPass" --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true --in $alignApk --out $SignedOut }
    if ($signLines) { Write-Host ($signLines -join "`n") }
    if ($LASTEXITCODE -ne 0) { throw "apksigner sign 失败（exit $LASTEXITCODE）`n$($signLines -join "`n")" }

    # 4) 自检一：apksigner verify --verbose 必须 PASS 且 v1/v2/v3 全 true
    $verifyLines = Invoke-Native { & $java -jar $apksigner verify --verbose --print-certs $SignedOut }
    $verifyText = $verifyLines -join "`n"
    # apksigner 会为 META-INF/*.version 这类未覆盖条目刷几十行 WARNING，纯噪音，折叠成计数
    $verifyNoise = @($verifyLines | Where-Object { $_ -match '^WARNING: ' }).Count
    Write-Host ((($verifyLines | Where-Object { $_ -notmatch '^WARNING: ' }) -join "`n"))
    if ($verifyNoise -gt 0) { Write-Host "（apksigner 警告 $verifyNoise 条：均为 META-INF 下 .version 文件不受 v1 签名保护，属正常）" }
    if ($LASTEXITCODE -ne 0) { throw "apksigner verify 失败（exit $LASTEXITCODE）`n$verifyText" }
    if ($verifyText -match 'DOES NOT VERIFY') { throw "APK 验签失败（DOES NOT VERIFY）`n$verifyText" }
    # apksigner 的措辞：v1 是 "Verified using v1 scheme (JAR signing): true"，
    # v2/v3 是 "Verified using vN scheme (APK Signature Scheme vN): true"
    $schemeExpect = @(
        'Verified using v1 scheme (JAR signing): true',
        'Verified using v2 scheme (APK Signature Scheme v2): true',
        'Verified using v3 scheme (APK Signature Scheme v3): true'
    )
    $schemeLines = ($verifyText -split "`n") | Where-Object { $_ -match '^Verified using v' }
    Write-Host ("签名方案：`n{0}" -f ($schemeLines -join "`n"))
    foreach ($expect in $schemeExpect) {
        if ($verifyText -notlike "*$expect*") {
            throw ("自检失败：{0} 未出现（要求 v1/v2/v3 全开）。实际方案行：{1}" -f $expect, ($schemeLines -join ' | '))
        }
    }

    # 5) 自检二：包内必须能看到注入的 classesN.dex 与 lib/arm64-v8a/libmetasec_ml.so
    $listLines = Invoke-Native { & $py $PyInject list $SignedOut $injDex }
    Write-Host ($listLines -join "`n")
    if ($LASTEXITCODE -ne 0) { throw ("自检失败：签名后的 APK 里没找到 {0} 或 {1}`n{2}" -f $injDex, $msSoEntry, ($listLines -join "`n")) }

    return @{ Dex = $injDex; Cert = (Get-ApkCertDigest $SignedOut) }
}

# ---------- 0. metasec 资产检查（缺失时给出明确提示，绝不闷头打坏包） ----------
$msDexFile = ''; $msSoFile = ''; $msSource = ''
$msCandidates = @()
if ($MetasecAssetDir) {
    $msCandidates += ,@((Resolve-Path $MetasecAssetDir).Path, "(-MetasecAssetDir 指定)")
} else {
    $msCandidates += ,@((Join-Path $AppDir 'app\src\main'), '主链 App（HougTime/app/src/main）')
    $msCandidates += ,@('D:\hongguo\HougTime-apitest\app\src\main', '已跑通的移植副本（HougTime-apitest，只读）')
}
foreach ($c in $msCandidates) {
    $cRoot = $c[0]
    $dexTry  = @((Join-Path $cRoot 'assets\metasec\metasec_ms.bin'), (Join-Path $cRoot 'metasec_ms.bin'))
    $soTry   = @((Join-Path $cRoot 'jniLibs\arm64-v8a\libmetasec_ml.so'), (Join-Path $cRoot 'libmetasec_ml.so'))
    $dHit = $dexTry | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    $sHit = $soTry   | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if ($dHit -and $sHit) { $msDexFile = $dHit; $msSoFile = $sHit; $msSource = $c[1]; break }
}
if ($msDexFile) {
    $dexBytes = [System.IO.File]::ReadAllBytes($msDexFile)
    if ($dexBytes.Length -lt 8 -or $dexBytes[0] -ne 0x64 -or $dexBytes[1] -ne 0x65 -or $dexBytes[2] -ne 0x78 -or $dexBytes[3] -ne 0x0A) {
        throw "metasec dex 资产不是合法 DEX（magic 应为 'dex\n'）: $msDexFile"
    }
    $soBytes = [System.IO.File]::ReadAllBytes($msSoFile)
    if ($soBytes.Length -lt 8 -or $soBytes[0] -ne 0x7F -or $soBytes[1] -ne 0x45 -or $soBytes[2] -ne 0x4C -or $soBytes[3] -ne 0x46) {
        throw "metasec so 资产不是合法 ELF: $msSoFile"
    }
    Write-Host ("[metasec] 资产就绪（{0}）: dex={1} ({2}B), so={3} ({4}B)" -f $msSource, (Split-Path -Leaf $msDexFile), (Get-Item -LiteralPath $msDexFile).Length, (Split-Path -Leaf $msSoFile), (Get-Item -LiteralPath $msSoFile).Length) -ForegroundColor Cyan
} else {
    $checked = ($msCandidates | ForEach-Object { "  - $($_[0]) [$($_[1])]" }) -join "`n"
    if ($AllowNoMetasec) {
        Write-Warning "[metasec] 未找到 metasec 资产，-AllowNoMetasec 已指定：64 位包将不含 metasec（dex+so 都缺）！`n$checked"
    } else {
        throw @"
[metasec] 64 位包需要注入 metasec，但找不到资产。已检查：
$checked
需要两个文件：metasec_ms.bin（官方 classes4.dex，269088B）+ libmetasec_ml.so（官方 arm64-v8a，4501136B）。
处理：把两份资产放进主链 HougTime/app/src/main 对应路径，或用 -MetasecAssetDir 指定目录；
仅紧急发版可加 -AllowNoMetasec 跳过注入（产出不含 metasec 的 arm64 包）。
"@
    }
}

# ---------- 1. 读版本 ----------
$gradle = Join-Path $AppDir 'app\build.gradle.kts'
$text = Get-Content -LiteralPath $gradle -Raw -Encoding UTF8
$vc = [int]([regex]::Match($text, 'versionCode\s*=\s*(\d+)').Groups[1].Value)
$vn = [regex]::Match($text, 'versionName\s*=\s*"([^"]+)"').Groups[1].Value
if ($vc -le 0 -or -not $vn) { throw "无法从 $gradle 读取版本号" }
Write-Host "版本: v$vn ($vc)" -ForegroundColor Cyan
if ($isDryRun) { Write-Host "dry-run：产物输出到 $outDir（不动 public\，禁 -Push）" -ForegroundColor Yellow }

if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
$workDir = Join-Path ([System.IO.Path]::GetTempPath()) ("hongguo-release-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $workDir -Force | Out-Null
Write-Host "中间产物目录: $workDir"

# 注入脚本写到临时目录（不进仓库）
$pyInject = Join-Path $workDir 'inject_metasec.py'
$pyCode = @'
import re, sys, zipfile

SO_ENTRY = "lib/arm64-v8a/libmetasec_ml.so"
SIG_SUFFIXES = (".sf", ".rsa", ".dsa", ".ec")

def is_old_sig(name):
    low = name.lower()
    if low == "meta-inf/manifest.mf":
        return True
    return low.startswith("meta-inf/") and low.endswith(SIG_SUFFIXES)

def root_dexes(names):
    out = {}
    for n in names:
        m = re.fullmatch(r"classes(\d*)\.dex", n)
        if m:
            out[1 if m.group(1) == "" else int(m.group(1))] = n
    return out

def cmd_inject(src, dex_path, so_path, dst):
    with zipfile.ZipFile(src) as zi:
        infos = zi.infolist()
        names = [i.filename for i in infos]
        dexes = root_dexes(names)
        mx = max(dexes) if dexes else 0
        gaps = [k for k in range(1, mx + 1) if k not in dexes]
        if gaps:
            sys.exit("[metasec] APK 根目录 dex 编号不连续，缺 %s；Android 不会加载断层后的 classesN.dex，中止注入" % gaps)
        nxt = mx + 1
        dex_entry = "classes.dex" if nxt == 1 else "classes%d.dex" % nxt
        if dex_entry in names:
            sys.exit("[metasec] 目标 dex 名已存在: %s" % dex_entry)
        stripped = []
        replaced = SO_ENTRY in names
        with zipfile.ZipFile(dst, "w") as zo:
            for it in infos:
                n = it.filename
                if is_old_sig(n):
                    stripped.append(n)
                    continue
                if n == SO_ENTRY:
                    continue
                ni = zipfile.ZipInfo(n, date_time=it.date_time)
                ni.compress_type = it.compress_type
                ni.external_attr = it.external_attr
                zo.writestr(ni, zi.read(n))
            with open(dex_path, "rb") as f:
                ddata = f.read()
            ni = zipfile.ZipInfo(dex_entry, date_time=(2026, 12, 5, 0, 0, 0))
            ni.compress_type = zipfile.ZIP_STORED
            zo.writestr(ni, ddata)
            with open(so_path, "rb") as f:
                sdata = f.read()
            ni = zipfile.ZipInfo(SO_ENTRY, date_time=(2026, 12, 5, 0, 0, 0))
            ni.compress_type = zipfile.ZIP_STORED
            zo.writestr(ni, sdata)
        print("INJECTED_DEX %s %d" % (dex_entry, len(ddata)))
        print("INJECTED_SO %s %d" % (SO_ENTRY, len(sdata)))
        print("STRIPPED_OLD_SIG %s" % (",".join(stripped) if stripped else "(none)"))
        print("REPLACED_EXISTING_SO %s" % replaced)

def cmd_list(apk, expect_dex):
    with zipfile.ZipFile(apk) as z:
        names = [i.filename for i in z.infolist()]
    dexes = root_dexes(names)
    seq = ",".join(dexes[k] for k in sorted(dexes))
    libs = [n for n in names if n.startswith("lib/")]
    sigs = [n for n in names if n.startswith("META-INF/") and (n.lower().endswith(SIG_SUFFIXES) or n.lower() == "meta-inf/manifest.mf")]
    print("DEX_SEQ %s" % seq)
    print("LIBS %s" % "|".join(libs))
    print("V1SIG %s" % ("|".join(sigs) if sigs else "(none)"))
    print("METASEC_SO_PRESENT %s" % (SO_ENTRY in names))
    ok = SO_ENTRY in names
    if expect_dex:
        ok = ok and (expect_dex in names)
    sys.exit(0 if ok else 2)

if __name__ == "__main__":
    mode = sys.argv[1]
    if mode == "inject":
        cmd_inject(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5])
    elif mode == "list":
        cmd_list(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else "")
    else:
        sys.exit("unknown mode: %s" % mode)
'@
[System.IO.File]::WriteAllText($pyInject, $pyCode, (New-Object System.Text.UTF8Encoding($false)))

# 上一版发布包的签名证书指纹（覆盖安装兼容性基线）
$baselineApk = Get-ChildItem -LiteralPath $publicDir -Filter 'hongguo-*.apk' -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
$baselineCert = ""
if ($baselineApk) {
    $baselineCert = Get-ApkCertDigest $baselineApk.FullName
    Write-Host ("[cert] 上一版基线: {0} sha256={1}" -f $baselineApk.Name, $baselineCert)
}

# ---------- 2. 构建（双 ABI：32 位 + 64 位，各打一次） ----------
$apkName32 = "hongguo-$vn.apk"
$apkName64 = "hongguo-$vn-arm64.apk"
$apkSrc = Join-Path $AppDir 'app\build\outputs\apk\debug\app-debug.apk'
$sha32 = ""; $sha64 = ""
$arm64Info = $null
foreach ($target in @('32', '64')) {
    $name = if ($target -eq '64') { $apkName64 } else { $apkName32 }
    Write-Host "构建中（abiTarget=$target）..." -ForegroundColor Cyan
    Push-Location $AppDir
    try {
        # PS5 下 gradle 的 stderr 警告会触发 NativeCommandError 中断，重定向吞掉
        & .\gradlew.bat :app:assembleDebug "-PabiTarget=$target" 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "构建失败（abiTarget=$target, exit $LASTEXITCODE）" }
    } finally {
        Pop-Location
    }
    if (-not (Test-Path -LiteralPath $apkSrc)) { throw "找不到构建产物: $apkSrc" }
    $rawApk = Join-Path $workDir ("raw-$target.apk")
    Copy-Item -LiteralPath $apkSrc -Destination $rawApk -Force

    # ---------- 3. metasec 注入 + 对齐 + 签名（仅 64 位；32 位保持现状） ----------
    $finalApk = $rawApk
    if ($target -eq '64') {
        if ($msDexFile) {
            Write-Host "[metasec] 注入 dex + so（64 位包）..." -ForegroundColor Cyan
            $signedApk = Join-Path $workDir 'metasec-signed.apk'
            $arm64Info = Publish-Arm64 -RawApk $rawApk -SignedOut $signedApk -DexFile $msDexFile -SoFile $msSoFile -PyInject $pyInject
            $finalApk = $signedApk
            Write-Host "[metasec] 注入完成: dex=$($arm64Info.Dex) so=$msSoEntry, 签名 v1/v2/v3 PASS" -ForegroundColor Green
        } else {
            Write-Warning "[metasec] 64 位包未注入 metasec（-AllowNoMetasec）"
        }
    } else {
        Write-Host "[metasec] 32 位包跳过注入：官方只提供 arm64-v8a 的 libmetasec_ml.so，32 位无对应 so，保持现状（gradle 签名）"
    }

    # 32 位包也验一次（gradle 签名，读校验，防坏包流出）
    $vLines = Invoke-Native { & $java -jar $apksigner verify --verbose $finalApk }
    if ($LASTEXITCODE -ne 0) { throw "最终包 apksigner verify 失败（abiTarget=$target, exit $LASTEXITCODE）`n$($vLines -join "`n")" }

    # ---------- 4. 拷包 + 最终 SHA-256（按最终签名后的文件算） ----------
    $apkDst = Join-Path $outDir $name
    Copy-Item -LiteralPath $finalApk -Destination $apkDst -Force
    $sizeMb = [math]::Round((Get-Item -LiteralPath $apkDst).Length / 1MB, 2)
    Write-Host "APK: $name ($sizeMb MB) [$outDir]" -ForegroundColor Green
    $sha = (Get-FileHash -LiteralPath $apkDst -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-Host "SHA-256: $sha"
    if ($target -eq '64') { $sha64 = $sha } else { $sha32 = $sha }

    # 签名钥匙与上一版发布包的一致性（覆盖安装兼容）
    $newCert = Get-ApkCertDigest $apkDst
    if ($baselineCert -and $newCert -and ($baselineCert -ne $newCert)) {
        Write-Warning ("签名证书与上一版发布包 {0} 不一致！已装旧版的设备覆盖安装会 INSTALL_FAILED_UPDATE_INCOMPATIBLE（旧={1} 新={2}）" -f $baselineApk.Name, $baselineCert, $newCert)
    }
}

# 删掉除本次两个新包之外的旧包（含上个版本的两个包）。
# BUG-116：光删工作区文件不够——旧包是 git 跟踪的发布物，不提交删除，
# 远端仓库与 CDN 上会永久累积历史 APK（按老 URL 仍可下到旧版本）。
# 记下文件名，-Push 时一并 git add（add 已跟踪但已删除的路径 = 暂存删除）。
# BUG-120：旧名单只看磁盘。若上一轮「不带 -Push」的运行已把旧包从工作区
# 删掉（删除停在未暂存状态），本轮 Get-ChildItem 就再也看不到它，$deletedOld
# 为空，git add 不会暂存那条删除，远端旧包继续存活。这里同时核对 git 索引
# 的跟踪清单，磁盘上没有的也补进待删列表。
$deletedOld = @()
$diskOld = @(Get-ChildItem -LiteralPath $outDir -Filter 'hongguo-*.apk' |
    Where-Object { $_.Name -ne $apkName32 -and $_.Name -ne $apkName64 } |
    ForEach-Object { $_.Name })
$trackedOld = @()
if (-not $isDryRun) {
    Push-Location $releaseDir
    try {
        $trackedOld = @(git ls-files -- 'public/hongguo-*.apk' |
            ForEach-Object { Split-Path -Leaf $_ } |
            Where-Object { $_ -ne $apkName32 -and $_ -ne $apkName64 })
    } finally {
        Pop-Location
    }
}
$oldNames = @($diskOld + $trackedOld | Sort-Object -Unique)
foreach ($name in $oldNames) {
    $p = Join-Path $outDir $name
    if (Test-Path -LiteralPath $p) {
        Write-Host "删除旧包 $name"
        Remove-Item -LiteralPath $p -Force
    } else {
        Write-Host "旧包 $name 工作区已删（上轮遗留未提交删除），本次提交一并移除"
    }
    $deletedOld += $name
}

# ---------- 5. update.json ----------
# apk/sha256 指向 32 位包：旧客户端只认这两个字段，保证它们继续可更新；
# apk64/sha256_64 供 64 位进程的新客户端使用（清单缺失时客户端回落 apk）。
# 两个 sha256 都按【最终签名后】的文件计算。

# 沿用旧清单里的 notes / mirrors / logApi（未显式传入时）
$oldNotes = ""; $oldMirrors = @(); $oldLogApi = ""
if (Test-Path -LiteralPath $manifest) {
    try {
        $old = Get-Content -LiteralPath $manifest -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($old.notes) { $oldNotes = [string]$old.notes }
        if ($old.mirrors) { $oldMirrors = @($old.mirrors) }
        if ($old.logApi) { $oldLogApi = [string]$old.logApi }
    } catch {
        Write-Warning "旧 update.json 解析失败，忽略: $($_.Exception.Message)"
    }
}
if (-not $Notes) { $Notes = $oldNotes }
$mirrorList = if ($Mirrors) { @($Mirrors -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) } else { @($oldMirrors) }
$apiValue = if ($LogApi) { $LogApi } else { $oldLogApi }

$obj = [ordered]@{
    versionCode = $vc
    versionName = $vn
    apk         = $apkName32
    notes       = $Notes
    sha256      = $sha32
    apk64       = $apkName64
    sha256_64   = $sha64
    mirrors     = @($mirrorList)
    logApi      = $apiValue
}
$json = $obj | ConvertTo-Json -Depth 4
[System.IO.File]::WriteAllText($manifest, $json, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "已生成 $manifest" -ForegroundColor Green

# 收尾：成功才清中间产物；失败时保留现场供排查
Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue

# ---------- 6. 可选：提交推送 ----------
if ($isDryRun -and $Push) { throw "dry-run（-OutDir 非 public\）不允许 -Push" }
if ($Push) {
    Push-Location $releaseDir
    try {
        $addPaths = @("public/$apkName32", "public/$apkName64", "public/update.json")
        foreach ($d in $deletedOld) { $addPaths += "public/$d" }
        git add -- $addPaths
        git commit -m "release: v$vn ($vc)"
        git push
        if ($LASTEXITCODE -ne 0) { throw "git push 失败" }
    } finally {
        Pop-Location
    }
    Write-Host "已推送，等 EdgeOne Pages 自动部署完成即可" -ForegroundColor Green
} else {
    Write-Host ""
    Write-Host "下一步："
    if ($isDryRun) {
        Write-Host "  （dry-run 结束）正式发版：.\release.ps1 [-Notes '...'] [-Push]"
    } else {
        Write-Host "  git add public/ ; git commit -m 'release: v$vn' ; git push    # 或带 -Push 重跑"
        Write-Host "  或直接： edgeone pages deploy （项目目录选 $releaseDir）"
    }
}
