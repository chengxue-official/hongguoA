<#
  红果TV 发版脚本（EdgeOne Pages 版，替代已作废的 wrangler deploy）

  做的事：
    1. 从 HougTime/app/build.gradle.kts 读 versionCode / versionName
    2. 调 gradlew assembleDebug 构建 APK 两次（-PabiTarget=32 / =64）
    3. 【metasec】32/64 位包在发布前各自注入 metasec 签名栈（各 ABI 的 so）：
       - 把 metasec_ms.bin（官方 classes4.dex）作为 APK 根目录下一个连续编号的
         classesN.dex 写入（InMemoryDexClassLoader 回退是禁用的，必须走根 dex 加载）
       - 把 libmetasec_ml.so 写入对应 ABI 目录（32 位 lib/armeabi-v7a/，64 位 lib/arm64-v8a/）
       - 注入后必须 zipalign -f -p 4，再 apksigner sign（v1/v2/v3 全开）
       - 自检：apksigner verify --verbose 必须 PASS 且 v1/v2/v3 全 true；
         包内必须看到注入的 classesN.dex 与对应 ABI 的 libmetasec_ml.so；
         任一失败立刻中止并打印原因，绝不产出坏包
       - 32 位 so+dex 用 deflate 压缩（STORED 会超 10MB，触发 Gitee raw 403）；64 位保持 STORED 原样
    4. 分别拷到 <OutDir>/hongguo-<versionName>.apk（32 位）与
       <OutDir>/hongguo-<versionName>-arm64.apk（64 位），删掉其它旧包
    5. 按两个【最终签名后】文件计算 SHA-256，生成 update.json（v2 schema）
    6. 可选 -Push：git add/commit/push（EdgeOne Pages 的 Git 集成会自动部署）

  metasec 资产查找顺序（32/64 位注入用，找到即用并打印来源）：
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
    [string]$KeyPass = "android",
    # -Push 时默认连带同步 Gitee 镜像；不想同步（例如只发 EdgeOne）就显式跳过。
    [switch]$SkipGitee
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
$msSoEntry64 = 'lib/arm64-v8a/libmetasec_ml.so'
$msSoEntry32 = 'lib/armeabi-v7a/libmetasec_ml.so'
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

# 把 metasec 的 classes4.dex（官方为 dex 039，Android 8+ 格式）降级成 dex 035，
# 否则 Android 5.1/7.1 的 ART 不认 039，classes4.dex 被跳过 → 运行时找不到 ms.bd.c.k3
# → dexL=2 → 取流 200 空体。d8 以 --min-api 21 重新输出 035，类与字符串集合不变。
function Convert-MetasecDexTo035 {
    param([string]$DexFile, [string]$D8Bat, [string]$JavaHome, [string]$TmpRoot)
    $bytes = [System.IO.File]::ReadAllBytes($DexFile)
    $magic = [System.Text.Encoding]::ASCII.GetString($bytes, 0, 7)
    if ($magic -ne "dex`n035") {
        if ($magic -ne "dex`n039") { throw "metasec dex 版本不是 035/039，未知格式: $magic" }
        $work = Join-Path $TmpRoot 'dex035'
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $inFile = Join-Path $work 'in035.dex'
        $bytes[4] = 0x30; $bytes[5] = 0x33; $bytes[6] = 0x35   # '039' -> '035'
        [System.IO.File]::WriteAllBytes($inFile, $bytes)
        $outDir = Join-Path $work 'out'
        New-Item -ItemType Directory -Path $outDir -Force | Out-Null
        $prevJava = $env:JAVA_HOME
        if ($JavaHome) { $env:JAVA_HOME = $JavaHome }
        try {
            $d8Lines = Invoke-Native { & $D8Bat --min-api 21 --output $outDir $inFile }
        } finally { $env:JAVA_HOME = $prevJava }
        if ($LASTEXITCODE -ne 0) { throw "d8 降级 metasec dex 失败（exit $LASTEXITCODE）`n$($d8Lines -join "`n")" }
        $outDex = Join-Path $outDir 'classes.dex'
        if (-not (Test-Path -LiteralPath $outDex)) { throw "d8 未产出 classes.dex: $outDex" }
        $ob = [System.IO.File]::ReadAllBytes($outDex)
        $om = [System.Text.Encoding]::ASCII.GetString($ob, 0, 7)
        if ($om -ne "dex`n035") { throw "d8 输出不是 dex 035: $om" }
        Write-Host ("[metasec] dex 降级 039 -> 035: {0} ({1}B) -> {2} ({3}B)" -f (Split-Path -Leaf $DexFile), $bytes.Length, $outDex, $ob.Length) -ForegroundColor Cyan
        return $outDex
    }
    return $DexFile
}

# 签名 + 全套自检（verify PASS、v1/v2/v3 全 true、包内必须出现注入的 dex 与 so）
# 32/64 位共用：SoEntry 区分 ABI，Deflate 让 32 位包压到 10MB 以内（Gitee raw 限制）。
function Publish-Metasec {
    param(
        [string]$RawApk,      # gradle 产物（debug 签名，注入会破坏旧签名）
        [string]$SignedOut,   # 最终签名产物路径
        [string]$DexFile,     # metasec_ms.bin（官方 classes4.dex）
        [string]$SoFile,      # libmetasec_ml.so（官方对应 ABI）
        [string]$PyInject,    # 注入脚本路径
        [string]$SoEntry,     # lib/arm64-v8a/... 或 lib/armeabi-v7a/...
        [switch]$Deflate      # 32 位用 deflate 压 so+dex；64 位保持 STORED 原样
    )
    $injApk   = Join-Path $workDir 'metasec-injected.apk'
    $alignApk = Join-Path $workDir 'metasec-aligned.apk'

    # 1) 注入 dex + so，顺带剥掉旧签名（META-INF/MANIFEST.MF、*.SF、*.RSA/DSA/EC）。
    #    重写 zip 会自然丢掉旧 v2/v3 签名块；v1 文件必须显式剥。
    $injLines = Invoke-Native { & $py $PyInject inject $RawApk $DexFile $SoFile $injApk $SoEntry $(if ($Deflate) { 'deflate' } else { 'stored' }) }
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

    # 5) 自检二：包内必须能看到注入的 classesN.dex 与对应 ABI 的 libmetasec_ml.so
    $listLines = Invoke-Native { & $py $PyInject list $SignedOut $injDex $SoEntry }
    Write-Host ($listLines -join "`n")
    if ($LASTEXITCODE -ne 0) { throw ("自检失败：签名后的 APK 里没找到 {0} 或 {1}`n{2}" -f $injDex, $SoEntry, ($listLines -join "`n")) }

    return @{ Dex = $injDex; Cert = (Get-ApkCertDigest $SignedOut) }
}

# ---------- 0. metasec 资产检查（缺失时给出明确提示，绝不闷头打坏包） ----------
$msDexFile = ''; $msSoFile = ''; $msSoFile32 = ''; $msSource = ''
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
    $soTry64 = @((Join-Path $cRoot 'jniLibs\arm64-v8a\libmetasec_ml.so'), (Join-Path $cRoot 'libmetasec_ml.so'))
    $soTry32 = @((Join-Path $cRoot 'jniLibs\armeabi-v7a\libmetasec_ml.so'))
    $dHit = $dexTry  | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    $sHit64 = $soTry64 | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    $sHit32 = $soTry32 | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if ($dHit -and $sHit64 -and $sHit32) {
        $msDexFile = $dHit; $msSoFile = $sHit64; $msSoFile32 = $sHit32; $msSource = $c[1]; break
    }
    # 兼容旧资产目录：只有 64 位 so 时记下，等循环结束统一报错（缺 32 位 so 必须中止）
    if ($dHit -and $sHit64 -and -not $msDexFile) {
        $msDexFile = $dHit; $msSoFile = $sHit64; $msSource = $c[1]
    }
}
if ($msDexFile) {
    $dexBytes = [System.IO.File]::ReadAllBytes($msDexFile)
    if ($dexBytes.Length -lt 8 -or $dexBytes[0] -ne 0x64 -or $dexBytes[1] -ne 0x65 -or $dexBytes[2] -ne 0x78 -or $dexBytes[3] -ne 0x0A) {
        throw "metasec dex 资产不是合法 DEX（magic 应为 'dex\n'）: $msDexFile"
    }
    foreach ($soPair in @(@($msSoFile, '64'), @($msSoFile32, '32'))) {
        $soF = $soPair[0]; $abi = $soPair[1]
        if (-not $soF -or -not (Test-Path -LiteralPath $soF)) { continue }
        $soBytes = [System.IO.File]::ReadAllBytes($soF)
        if ($soBytes.Length -lt 8 -or $soBytes[0] -ne 0x7F -or $soBytes[1] -ne 0x45 -or $soBytes[2] -ne 0x4C -or $soBytes[3] -ne 0x46) {
            throw "metasec $abi 位 so 资产不是合法 ELF: $soF"
        }
    }
    Write-Host ("[metasec] 资产就绪（{0}）: dex={1} ({2}B), so64={3} ({4}B), so32={5} ({6}B)" -f $msSource, (Split-Path -Leaf $msDexFile), (Get-Item -LiteralPath $msDexFile).Length, (Split-Path -Leaf $msSoFile), (Get-Item -LiteralPath $msSoFile).Length, (Split-Path -Leaf $msSoFile32), $(if ($msSoFile32 -and (Test-Path -LiteralPath $msSoFile32)) { (Get-Item -LiteralPath $msSoFile32).Length } else { 0 })) -ForegroundColor Cyan
}
if (-not $msSoFile32 -or -not (Test-Path -LiteralPath $msSoFile32)) {
    $checked = ($msCandidates | ForEach-Object { "  - $($_[0]) [$($_[1])]" }) -join "`n"
    if ($AllowNoMetasec) {
        Write-Warning "[metasec] 未找到 32 位 so（jniLibs\armeabi-v7a\libmetasec_ml.so），-AllowNoMetasec 已指定：32 位包将不含 metasec！`n$checked"
        $msSoFile32 = ''
    } else {
        throw @"
[metasec] 32 位包需要注入 metasec，但找不到 32 位 so。已检查：
$checked
需要把官方 7.4.9.32 的 lib/armeabi-v7a/libmetasec_ml.so（3306768B）放进主链 HougTime/app/src/main/jniLibs/armeabi-v7a/；
或用 -MetasecAssetDir 指定目录（内含 jniLibs\armeabi-v7a\libmetasec_ml.so）；
仅紧急发版可加 -AllowNoMetasec 跳过 32 位注入。
"@
    }
}
if (-not $msDexFile -or -not $msSoFile) {
    $checked = ($msCandidates | ForEach-Object { "  - $($_[0]) [$($_[1])]" }) -join "`n"
    if ($AllowNoMetasec) {
        Write-Warning "[metasec] 未找到 64 位 metasec 资产，-AllowNoMetasec 已指定：64 位包将不含 metasec！`n$checked"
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

# P0：versionCode 必须严格大于线上清单的版本号。
# UpdateChecker 用「> 本地」判定有更新，版本号没涨就发版 → 线上包换了、SHA 变了，
# 但已装用户永远收不到更新，属于「发了个寂寞」。
$aapt2 = Join-Path $bt 'aapt2.exe'
if (Test-Path -LiteralPath $manifest) {
    try {
        $prevVc = [int](Get-Content -LiteralPath $manifest -Raw -Encoding UTF8 | ConvertFrom-Json).versionCode
        if ($prevVc -ge $vc) {
            throw "版本号未递增：当前 update.json 是 $prevVc，本次 gradle 是 $vc。请先改 app/build.gradle.kts 的 versionCode/versionName"
        }
        Write-Host "版本递增检查: $prevVc -> $vc OK" -ForegroundColor DarkGray
    } catch [System.Management.Automation.RuntimeException] {
        throw
    } catch {
        Write-Warning "旧 update.json 版本号读取失败，跳过递增检查: $($_.Exception.Message)"
    }
}
if ($isDryRun) { Write-Host "dry-run：产物输出到 $outDir（不动 public\，禁 -Push）" -ForegroundColor Yellow }

if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
$workDir = Join-Path ([System.IO.Path]::GetTempPath()) ("hongguo-release-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $workDir -Force | Out-Null
Write-Host "中间产物目录: $workDir"

# metasec dex 降级：官方 classes4.dex 是 dex 039，旧 ART（Android 5.1/7.1）不加载，
# 注入前统一转成 dex 035（结果与官方其余 dex 一致）。
if ($msDexFile) {
    $msDexFile = Convert-MetasecDexTo035 -DexFile $msDexFile -D8Bat (Join-Path $bt 'd8.bat') -JavaHome $env:JAVA_HOME -TmpRoot $workDir
}

# 注入脚本写到临时目录（不进仓库）
# 用法：inject <src> <dex> <so> <dst> <so_entry> <stored|deflate>
#       list  <apk> [expect_dex] [expect_so]
$pyInject = Join-Path $workDir 'inject_metasec.py'
$pyCode = @'
import re, sys, zipfile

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

def cmd_inject(src, dex_path, so_path, dst, so_entry, compression):
    ctype = zipfile.ZIP_STORED if compression == "stored" else zipfile.ZIP_DEFLATED
    if compression == "deflate":
        import zlib
        ctype = zipfile.ZIP_DEFLATED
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
        replaced = so_entry in names
        with zipfile.ZipFile(dst, "w", ctype) as zo:
            for it in infos:
                n = it.filename
                if is_old_sig(n):
                    stripped.append(n)
                    continue
                if n == so_entry:
                    continue
                ni = zipfile.ZipInfo(n, date_time=it.date_time)
                ni.compress_type = it.compress_type
                ni.external_attr = it.external_attr
                zo.writestr(ni, zi.read(n))
            with open(dex_path, "rb") as f:
                ddata = f.read()
            ni = zipfile.ZipInfo(dex_entry, date_time=(2026, 12, 5, 0, 0, 0))
            ni.compress_type = ctype
            zo.writestr(ni, ddata)
            with open(so_path, "rb") as f:
                sdata = f.read()
            ni = zipfile.ZipInfo(so_entry, date_time=(2026, 12, 5, 0, 0, 0))
            ni.compress_type = ctype
            zo.writestr(ni, sdata)
        print("INJECTED_DEX %s %d" % (dex_entry, len(ddata)))
        print("INJECTED_SO %s %d" % (so_entry, len(sdata)))
        print("STRIPPED_OLD_SIG %s" % (",".join(stripped) if stripped else "(none)"))
        print("REPLACED_EXISTING_SO %s" % replaced)

def cmd_list(apk, expect_dex, expect_so):
    with zipfile.ZipFile(apk) as z:
        infos = z.infolist()
    names = [i.filename for i in infos]
    dexes = root_dexes(names)
    seq = ",".join(dexes[k] for k in sorted(dexes))
    libs = [n for n in names if n.startswith("lib/")]
    sigs = [n for n in names if n.startswith("META-INF/") and (n.lower().endswith(SIG_SUFFIXES) or n.lower() == "meta-inf/manifest.mf")]
    print("DEX_SEQ %s" % seq)
    print("LIBS %s" % "|".join(libs))
    print("V1SIG %s" % ("|".join(sigs) if sigs else "(none)"))
    print("METASEC_SO_PRESENT %s" % (expect_so in names if expect_so else any("libmetasec_ml.so" in n for n in names)))
    ok = True
    if expect_so:
        ok = ok and (expect_so in names)
    if expect_dex:
        ok = ok and (expect_dex in names)
    sys.exit(0 if ok else 2)

if __name__ == "__main__":
    mode = sys.argv[1]
    if mode == "inject":
        cmd_inject(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7] if len(sys.argv) > 7 else "stored")
    elif mode == "list":
        cmd_list(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else "", sys.argv[4] if len(sys.argv) > 4 else "")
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
$arm64Info = $null; $arm32Info = $null
foreach ($target in @('32', '64')) {
    $name = if ($target -eq '64') { $apkName64 } else { $apkName32 }
    Write-Host "构建中（abiTarget=$target）..." -ForegroundColor Cyan
    Push-Location $AppDir
    try {
        # PS5 下 gradle 的 stderr 警告会触发 NativeCommandError 中断（$ErrorActionPreference='Stop'
        # 时 native stderr 直接抛），必须走 Invoke-Native 包一层；重定向吞掉不影响退出码判定。
        Invoke-Native { & .\gradlew.bat :app:assembleDebug "-PabiTarget=$target" } | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "构建失败（abiTarget=$target, exit $LASTEXITCODE）" }
    } finally {
        Pop-Location
    }
    if (-not (Test-Path -LiteralPath $apkSrc)) { throw "找不到构建产物: $apkSrc" }
    # P0：清单里的版本号取自 gradle，但用户装的是 APK 里的 manifest 版本。
    # 增量构建复用旧 app-debug.apk 时二者会背离（清单 194 / 包内 193），
    # 用户装完仍提示更新，陷入「更新了还是旧版」死循环。这里按包内实际值校验。
    if (Test-Path -LiteralPath $aapt2) {
        $badging = (Invoke-Native { & $aapt2 dump badging $apkSrc }) -join "`n"
        $apkVc = [regex]::Match($badging, "versionCode='(\d+)'").Groups[1].Value
        $apkVn = [regex]::Match($badging, "versionName='([^']+)'").Groups[1].Value
        if ($apkVc -and [int]$apkVc -ne $vc) {
            throw "包内 versionCode=$apkVc 与 gradle 的 $vc 不一致（增量构建复用了旧产物？先 clean）"
        }
        if ($apkVn -and $apkVn -ne $vn) {
            throw "包内 versionName=$apkVn 与 gradle 的 $vn 不一致"
        }
        Write-Host "包内版本校验: v$apkVn ($apkVc) OK" -ForegroundColor DarkGray
    } else {
        Write-Warning "找不到 aapt2，跳过包内版本校验"
    }
    $rawApk = Join-Path $workDir ("raw-$target.apk")
    Copy-Item -LiteralPath $apkSrc -Destination $rawApk -Force

    # ---------- 3. metasec 注入 + 对齐 + 签名（32/64 位都注入，各自 ABI 的 so） ----------
    $finalApk = $rawApk
    if ($target -eq '64') {
        if ($msDexFile -and $msSoFile) {
            Write-Host "[metasec] 注入 dex + so（64 位包, STORED）..." -ForegroundColor Cyan
            $signedApk = Join-Path $workDir 'metasec-signed-64.apk'
            $arm64Info = Publish-Metasec -RawApk $rawApk -SignedOut $signedApk -DexFile $msDexFile -SoFile $msSoFile -PyInject $pyInject -SoEntry $msSoEntry64
            $finalApk = $signedApk
            Write-Host "[metasec] 注入完成: dex=$($arm64Info.Dex) so=$msSoEntry64, 签名 v1/v2/v3 PASS" -ForegroundColor Green
        } else {
            Write-Warning "[metasec] 64 位包未注入 metasec（-AllowNoMetasec）"
        }
    } else {
        if ($msDexFile -and $msSoFile32) {
            Write-Host "[metasec] 注入 dex + so（32 位包, DEFLATE）..." -ForegroundColor Cyan
            $signedApk = Join-Path $workDir 'metasec-signed-32.apk'
            $arm32Info = Publish-Metasec -RawApk $rawApk -SignedOut $signedApk -DexFile $msDexFile -SoFile $msSoFile32 -PyInject $pyInject -SoEntry $msSoEntry32 -Deflate
            $finalApk = $signedApk
            Write-Host "[metasec] 注入完成: dex=$($arm32Info.Dex) so=$msSoEntry32, 签名 v1/v2/v3 PASS" -ForegroundColor Green
        } else {
            Write-Warning "[metasec] 32 位包未注入 metasec（-AllowNoMetasec）"
        }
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
        # P0：PS 5.1 下 native 命令非零退出不抛异常，必须逐个查退出码。
        # 之前只查了 git push，git add 只要有一个不存在的 pathspec 就整条静默失效，
        # git commit 无变更也 exit 1，结果「打印已推送、线上还是旧版」。
        # 另：$ErrorActionPreference='Stop' 时 git 写到 stderr 的正常提示（"To https://…"）
        # 也会抛 NativeCommandError，所以一律走 Invoke-Native 包一层。
        Invoke-Native { & git add -- $addPaths } | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "git add 失败（exit $LASTEXITCODE），待添加路径：$($addPaths -join ', ')" }
        $staged = (Invoke-Native { & git diff --cached --name-only }) -join "`n"
        if (-not $staged) { throw "git add 之后暂存区为空：发布物没有变化，或路径全部不存在" }
        Invoke-Native { & git commit -m "release: v$vn ($vc)" } | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "git commit 失败（exit $LASTEXITCODE）" }
        Invoke-Native { & git push } | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "git push 失败" }
        # 推送后核对远端确实是本次版本，避免「假成功」
        $headVc = ((Invoke-Native { & git show HEAD:public/update.json }) -join "`n" | ConvertFrom-Json).versionCode
        if ([int]$headVc -ne $vc) { throw "推送后 HEAD 里的 update.json versionCode=$headVc，与本次 $vc 不符" }
    } finally {
        Pop-Location
    }
    # P0：Gitee 镜像同步必须在流水线内，否则会漏跑（2.3.11 就漏过一次，
    # 镜像停在 2.3.10，而客户端把 Gitee 排在候选前面 → 先下到错误包再换源）。
    $syncScript = Join-Path (Split-Path -Parent $releaseDir) 'tools\sync_gitee.ps1'
    if (-not $SkipGitee) {
        if (Test-Path -LiteralPath $syncScript) {
            Write-Host "同步 Gitee 镜像..." -ForegroundColor Cyan
            & powershell -ExecutionPolicy Bypass -File $syncScript
            if ($LASTEXITCODE -ne 0) { Write-Warning "Gitee 镜像同步失败（exit $LASTEXITCODE），客户端会回落到 EdgeOne" }
        } else {
            Write-Warning "找不到 $syncScript，跳过 Gitee 镜像同步"
        }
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
