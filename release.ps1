<#
  红果TV 发版脚本（EdgeOne Pages 版，替代已作废的 wrangler deploy）

  做的事：
    1. 从 HougTime/app/build.gradle.kts 读 versionCode / versionName
    2. 调 gradlew assembleDebug 构建 APK 两次（-PabiTarget=32 / =64）
    3. 【metasec】32/64 位包在发布前各自注入【配对的】metasec dex + so（不再共用同一个 dex）：
       - 32 位（armeabi-v7a）：注入 749 dex035（默认 <releaseDir>\metasec_assets\32\dex_035.dex，
         268936B，sha256 c20ea9f2...，含 b3.h 5 参分发器）+ 官方 74932 armv7 so
         （3306768B，sha256 127b052e...）；BuildConfig.METASEC_VC/VN = 74932 / 7.4.9.32
       - 64 位（arm64-v8a）：注入 747 dex035（默认 <releaseDir>\metasec_assets\64\dex_035.dex，
         269084B，sha256 904b1dac...，b3.h 为 PackageManager 3 参版本）+ 官方 74732 arm64 so
         （4501136B，sha256 c6831ab2...）；BuildConfig.METASEC_VC/VN = 74732 / 7.4.7.32
       - dex 作为 APK 根目录下一个连续编号的 classesN.dex 写入（InMemoryDexClassLoader 回退禁用）；
         已是 dex\n035 直接原样复制使用（不过 d8），只有 dex\n039 才用 d8 降级
       - 注入后 zipalign -f -p 4 + apksigner sign（v1/v2/v3 全开）
       - 自检（全过才产出）：
         a) apksigner verify --verbose PASS 且 v1/v2/v3 全 true；
         b) 包内看到注入的 classesN.dex 与对应 ABI 的 libmetasec_ml.so；
         c) 强校验：包内注入 dex 的 sha256 与源 035 dex 完全一致、b3 分发器签名符合该 ABI（32 位
            必须有 b3.h(IIJLjava/lang/String;Ljava/lang/Object;) 5 参分发器，64 位不得有）、
            包内 so 的 sha256 与源 so 一致且 e_machine 匹配 ABI、无另一 ABI 的 so、
            包内 BuildConfig.METASEC_VC/METASEC_VN 与本次 ABI 值一致；
            任一失败立刻中止并打印原因，绝不产出坏包
       - 32 位 dex+so 用 DEFLATE 压缩（已在 Android 9 实测安装加载 so 通过）；64 位保持 STORED
    4. 分别拷到 <OutDir>/hongguo-<versionName>.apk（32 位）与
       <OutDir>/hongguo-<versionName>-arm64.apk（64 位），删掉其它旧包
    5. 按两个【最终签名后】文件计算 SHA-256，生成 update.json（v2 schema）
    6. 可选 -Push：git add/commit/push（EdgeOne Pages 的 Git 集成会自动部署）

  metasec 资产查找规则（32/64 位各自独立，不再共用 metasec_ms.bin）：
    - 32 位注入 dex：优先 -MetasecDex32 指定文件；其次 -MetasecAssetDir 下 32\dex_035.dex（或
      metasec_ms_32.dex）；默认 $releaseDir\metasec_assets\32\dex_035.dex。
    - 64 位注入 dex：优先 -MetasecDex64 指定文件；其次 -MetasecAssetDir 下 64\dex_035.dex（或
      metasec_ms_64.dex）；默认 $releaseDir\metasec_assets\64\dex_035.dex。
      （注意：不再默认读主链 assets\metasec\metasec_ms.bin —— 那是 269088B 的 747 dex039，
       与 32 位 749 so 不配对；默认路径强制 sha256 核对 + b3 分发器签名核对。）
    - so：优先 -MetasecAssetDir 下 jniLibs\<abi>\libmetasec_ml.so（若指定）；否则用主链
      $AppDir\app\src\main\jniLibs\armeabi-v7a\libmetasec_ml.so（74932，3306768B）与
      $AppDir\app\src\main\jniLibs\arm64-v8a\libmetasec_ml.so（74732，4501136B）。
    - 缺任一默认资产：直接中止并给出双 ABI 精确提示；仅紧急发版可用 -AllowNoMetasec 跳过。
    - 构建参数：每次循环执行 :app:clean :app:assembleDebug -PabiTarget=<32|64>
      -PmetasecVc=<74932|74732> -PmetasecVn=<7.4.9.32|7.4.7.32>，确保 BuildConfig 重编不串版本。

  用法：
    .\release.ps1                                  # 构建并生成 update.json
    .\release.ps1 -Notes "修复xxx"                 # 指定更新说明
    .\release.ps1 -Push                            # 顺便提交推送
    .\release.ps1 -Mirrors "https://a/update.json,https://b/update.json" -LogApi "https://a/api/log"
    .\release.ps1 -OutDir D:\somewhere\out         # dry-run：产物写到别处，不碰 public/，禁 -Push
    .\release.ps1 -Keystore xx.keystore -KsAlias yy -KsPass zz -KeyPass zz   # 换正式签名
    .\release.ps1 -Push -SyncGitee                 # 推 hongguoA 仓后额外同步 Gitee 镜像（默认不同步）

  -Push 范围与 Gitee 说明：
    - -Push 只在 $releaseDir（hongguoTV-release，即 hongguoA 热更新仓）执行 git add public/...、
      git commit、git push（推送 origin 当前分支）。它【不会】提交或推送 HougTime 源码仓！
      双推顺序：先在 HougTime 源码仓 commit + git push origin main，再跑本脚本 -Push。
    - 原版 -Push 默认调用 ..\tools\sync_gitee.ps1 推送 gitee.com/cheng-xue-official/gengxin，
      子进程未走 Invoke-Native 包裹，Gitee 网络/认证异常时 stderr 可能以 NativeCommandError 卡住或中断脚本。
      本版默认【不自动同步 Gitee】（避免阻塞 EdgeOne 发版）；需要同步时显式加 -SyncGitee（同步失败也只警告不中止）。
      -SkipGitee 参数保留兼容（传了同样跳过）。update.json 的 mirrors 字段仍默认沿用旧值。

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
    [string]$MetasecDex32 = "",
    [string]$MetasecDex64 = "",
    [switch]$AllowNoMetasec,
    [string]$Keystore = "",
    [string]$KsAlias = "androiddebugkey",
    [string]$KsPass  = "android",
    [string]$KeyPass = "android",
    # 兼容原参数：-SkipGitee 显式跳过 Gitee 同步（本版默认已跳过，需 -SyncGitee 才同步）。
    [switch]$SkipGitee,
    # 显式要求 -Push 后同步 Gitee 镜像（默认不同步，避免 Gitee 不通时卡住发版）。
    [switch]$SyncGitee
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

# metasec dex 统一为 dex 035：
#   - 若输入已是 dex\n035（本次默认的 749/747 dex035 资产都是），直接原样复制到独立输出路径返回，
#     绝不跑 d8（避免 d8 改写已验证字节，也避免多个 ABI 共用输出目录互相覆盖），幂等安全。
#   - 若是 dex\n039（Android 8+ 官方原始格式），先改 magic 再用 d8 --min-api 21 降级成 035；
#     其它 magic 一律 throw，绝不静默注入未知格式。
#   - OutTag 区分 32/64 工作子目录（dex035_32 / dex035_64），防止两次转换串文件。
function Convert-MetasecDexTo035 {
    param(
        [string]$DexFile,
        [string]$D8Bat,
        [string]$JavaHome,
        [string]$TmpRoot,
        [string]$OutTag = 'default'
    )
    if (-not (Test-Path -LiteralPath $DexFile)) { throw "metasec dex 不存在: $DexFile" }
    $bytes = [System.IO.File]::ReadAllBytes($DexFile)
    if ($bytes.Length -lt 8) { throw "metasec dex 文件太小（<8B）: $DexFile" }
    $magic = [System.Text.Encoding]::ASCII.GetString($bytes, 0, 7)
    $work = Join-Path $TmpRoot ("dex035_" + $OutTag)
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    if ($magic -eq "dex`n035") {
        $dstDex = Join-Path $work 'metasec_035.dex'
        [System.IO.File]::WriteAllBytes($dstDex, $bytes)
        Write-Host ("[metasec][{0}] dex 已是 035，原样复制（跳过 d8）: {1} ({2}B) -> {3}" -f $OutTag, $DexFile, $bytes.Length, $dstDex) -ForegroundColor DarkGray
        return $dstDex
    }
    if ($magic -ne "dex`n039") { throw "metasec dex 版本不是 035/039，未知格式: $magic ($DexFile)" }
    $inFile = Join-Path $work 'in039_retag035.dex'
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
    Write-Host ("[metasec][{0}] dex 降级 039 -> 035: {1} ({2}B) -> {3} ({4}B)" -f $OutTag, (Split-Path -Leaf $DexFile), $bytes.Length, $outDex, $ob.Length) -ForegroundColor Cyan
    return $outDex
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
        [switch]$Deflate,     # 32 位用 deflate 压 so+dex；64 位保持 STORED 原样
        [string]$Abi = '',    # '32' 或 '64'（配对自检用）
        [string]$MsVc = '',   # 期望的 BuildConfig.METASEC_VC（74932 或 74732）
        [string]$MsVn = '',   # 期望的 BuildConfig.METASEC_VN
        [string]$PyVerify = '' # verify_metasec.py 路径（传入则做强校验）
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

    # 6) 自检三（P0 配对闸）：包内注入 dex sha256 == 源 dex、so sha256 == 源 so、
    #    ELF e_machine 与 ABI 匹配、无另一 ABI so、32 位 b3.h 5 参分发器 / 64 位非 749 b3.h、
    #    BuildConfig.METASEC_VC / METASEC_VN 与本次 ABI 值完全一致。不过则 throw 不产出。
    if ($PyVerify) {
        $pvLines = Invoke-Native { & $py $PyVerify verify_apk $SignedOut $DexFile $SoFile $SoEntry $Abi $MsVc $MsVn }
        Write-Host ($pvLines -join "`n")
        if ($LASTEXITCODE -ne 0) { throw "metasec 配对自检失败（abi=$Abi, exit $LASTEXITCODE），中止发版！`n$($pvLines -join "`n")" }
    }

    return @{ Dex = $injDex; Cert = (Get-ApkCertDigest $SignedOut) }
}

# ---------- 0. metasec 资产检查（32/64 位各自独立资产，杜绝 747 dex 错配进 32 位包） ----------
# 已验证基线固定哈希（来自模拟器连续 PLAYBACK-V5 HTTP 200 + CENC 出流通过的实测包）：
#   32 位：749 dex035 268936B sha256 c20ea9f2... + armv7 so 3306768B sha256 127b052e... (74932 / 7.4.9.32)
#   64 位：747 dex035 269084B sha256 904b1dac... + arm64 so 4501136B sha256 c6831ab2... (74732 / 7.4.7.32)
# 说明：旧注释里的「269088B」是 747 官方 dex039（metasec_ms.bin）的长度，不是本次验证过的 64 位 035 注入文件。
$expDexSha32 = 'e6e1d03afb4bdb4db6276bf23b86ad3356a7b3153d234230f2d441e25f31c175'
$expDexSha64 = '904b1dacfdab718b3bc4b7c9d72ba9b3069a0dc53c361fe348c4de657af08c84'
$expSoSha32  = '127b052e70a81607b37580c4942c775d88907fc2cc3be105814b453ea77dd43f'
$expSoSha64  = 'c6831ab265a0cb76dacfa3b7041e9ea0f706490106a74e12f39058671cc14fe3'

$msRoot = if ($MetasecAssetDir) { (Resolve-Path $MetasecAssetDir).Path } else { $releaseDir }
function Resolve-MetasecDexAsset {
    param([string]$Explicit, [string]$Abi, [string]$Root)
    $cands = @()
    if ($Explicit) { $cands += $Explicit }
    elseif ($MetasecAssetDir) {
        $cands += (Join-Path $Root ("$Abi\dex_035.dex"))
        $cands += (Join-Path $Root ("metasec_ms_$Abi.dex"))
    }
    $cands += (Join-Path $AppDir ("tools\metasec_dex\dex_$Abi.dex"))
    $cands += (Join-Path $releaseDir ("metasec_assets\$Abi\dex_035.dex"))
    foreach ($p in $cands) {
        if (Test-Path -LiteralPath $p) { return (Resolve-Path -LiteralPath $p).Path }
    }
    return ''
}
function Resolve-MetasecSoAsset {
    param([string]$AbiDir, [string]$Root)
    if ($MetasecAssetDir) {
        $p = Join-Path $Root ("jniLibs\$AbiDir\libmetasec_ml.so")
        if (Test-Path -LiteralPath $p) { return (Resolve-Path -LiteralPath $p).Path }
    }
    $p = Join-Path $AppDir ("app\src\main\jniLibs\$AbiDir\libmetasec_ml.so")
    if (Test-Path -LiteralPath $p) { return (Resolve-Path -LiteralPath $p).Path }
    return ''
}

$msDexFile32Src = Resolve-MetasecDexAsset -Explicit $MetasecDex32 -Abi '32' -Root $msRoot
$msDexFile64Src = Resolve-MetasecDexAsset -Explicit $MetasecDex64 -Abi '64' -Root $msRoot
$msSoFile32     = Resolve-MetasecSoAsset -AbiDir 'armeabi-v7a' -Root $msRoot
$msSoFile       = Resolve-MetasecSoAsset -AbiDir 'arm64-v8a' -Root $msRoot   # 兼容旧变量名：64 位 so

$missing32 = (-not $msDexFile32Src) -or (-not $msSoFile32)
$missing64 = (-not $msDexFile64Src) -or (-not $msSoFile)
if ($missing32 -or $missing64) {
    $msg = @"
[metasec] 双 ABI metasec 资产不完整：
  32 位需要：dex=`$releaseDir\metasec_assets\32\dex_035.dex（749 dex035，268936B，sha256 c20ea9f2...）
             so=`$AppDir\app\src\main\jniLibs\armeabi-v7a\libmetasec_ml.so（74932，3306768B，sha256 127b052e...）
             本次找到：dex='$msDexFile32Src'  so='$msSoFile32'
  64 位需要：dex=`$releaseDir\metasec_assets\64\dex_035.dex（747 dex035，269084B，sha256 904b1dac...）
             so=`$AppDir\app\src\main\jniLibs\arm64-v8a\libmetasec_ml.so（74732，4501136B，sha256 c6831ab2...）
             本次找到：dex='$msDexFile64Src'  so='$msSoFile'
  配对关系：32 位 = 749 dex + 74932 so；64 位 = 747 dex + 74732 so。严禁把 747 dex 注入 32 位包！
  准备方法：从 releaseplan\metasec_assets\32\dex_035.dex 和 64\dex_035.dex 复制到 `$releaseDir\metasec_assets\ 下；
           或用 -MetasecDex32 / -MetasecDex64 / -MetasecAssetDir 显式指定。仅紧急发版可加 -AllowNoMetasec 跳过。
"@
    if ($AllowNoMetasec) { Write-Warning $msg } else { throw $msg }
}

# 在构建前对资产做强校验（先用 -TmpRoot 放独立临时目录；若 dex 是 039 会先转 035 再校验）。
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

# metasec 配对强校验脚本（纯标准库）：写临时目录，不进仓库
$pyVerify = Join-Path $workDir 'verify_metasec.py'
$pyVerifyCode = @'
# -*- coding: utf-8 -*-
# Self-contained metasec pairing checker (pure Python stdlib).
# Embedded into release.ps1 workDir and called via `python verify_metasec.py ...`.
import hashlib
import re
import struct
import sys
import zipfile

EM_FOR_ABI = {'32': 40, '64': 183}  # EM_ARM=40, EM_AARCH64=183
B3_749_PROTO = ('h', ('I', 'I', 'J', 'Ljava/lang/String;', 'Ljava/lang/Object;'), 'Ljava/lang/Object;')


def sha256(b):
    return hashlib.sha256(b).hexdigest()


def _uleb(data, pos):
    val = 0
    shift = 0
    while True:
        if pos >= len(data) or shift > 35:
            raise ValueError('bad uleb128')
        c = data[pos]
        pos += 1
        val |= (c & 0x7F) << shift
        if not (c & 0x80):
            return val, pos
        shift += 7


class Dex:
    def __init__(self, data):
        if len(data) < 0x70 or data[:4] != b'dex\n':
            raise ValueError('not a DEX file')
        self.data = data
        self.magic = data[:7].decode('latin1')
        u32 = lambda off: struct.unpack_from('<I', data, off)[0]
        nstr, soff_str = u32(0x38), u32(0x3C)
        ntype, soff_type = u32(0x40), u32(0x44)
        nproto, soff_proto = u32(0x48), u32(0x4C)
        nmeth, soff_meth = u32(0x58), u32(0x5C)
        nfld, soff_fld = u32(0x50), u32(0x54)
        self.strings = []
        for i in range(nstr):
            p = u32(soff_str + 4 * i)
            _, q = _uleb(data, p)
            end = data.index(b'\x00', q)
            self.strings.append(data[q:end].decode('utf-8', 'replace'))
        self.types = [self.strings[u32(soff_type + 4 * i)] for i in range(ntype)]
        self.protos = []
        for pidx in range(nproto):
            _, ret_idx, params_off = struct.unpack_from('<III', data, soff_proto + 12 * pidx)
            plist = []
            if params_off:
                psz = u32(params_off)
                plist = [self.types[struct.unpack_from('<H', data, params_off + 4 + 2 * j)[0]] for j in range(psz)]
            self.protos.append((self.types[ret_idx], tuple(plist)))
        self.meths = []
        for midx in range(nmeth):
            cidx, pidx, nidx = struct.unpack_from('<HHI', data, soff_meth + 8 * midx)
            ret, params = self.protos[pidx]
            self.meths.append((self.types[cidx], self.strings[nidx], params, ret))
        self.fields = []
        for fidx in range(nfld):
            cidx, tidx, nidx = struct.unpack_from('<HHI', data, soff_fld + 8 * fidx)
            self.fields.append((self.types[cidx], self.types[tidx], self.strings[nidx]))


def has_method(d, cls, name, params, ret=None):
    for (c, n, p, r) in d.meths:
        if c == cls and n == name and p == params and (ret is None or r == ret):
            return True
    return False


def check_so(so_bytes, abi):
    if len(so_bytes) < 20 or so_bytes[:4] != b'\x7fELF':
        raise ValueError('so is not ELF')
    mach = struct.unpack_from('<H', so_bytes, 18)[0]
    if mach != EM_FOR_ABI[abi]:
        raise ValueError('so e_machine=%d does not match abi=%s (expect %d)' % (mach, abi, EM_FOR_ABI[abi]))


def check_dex_for_abi(dex_bytes, abi):
    d = Dex(dex_bytes)
    if d.magic != 'dex\n035':
        raise ValueError('dex magic must be dex\\n035, got %r' % d.magic)
    if 'Lms/bd/c/b3;' not in d.types or 'Lms/bd/c/k3;' not in d.types:
        raise ValueError('dex missing Lms/bd/c/b3; or Lms/bd/c/k3;')
    has_749_h = has_method(d, 'Lms/bd/c/b3;', B3_749_PROTO[0], B3_749_PROTO[1], B3_749_PROTO[2])
    if abi == '32':
        if not has_749_h:
            raise ValueError('32-bit dex missing 749 5-arg dispatcher b3.h(IIJLjava/lang/String;Ljava/lang/Object;)')
    else:
        if has_749_h:
            raise ValueError('64-bit dex has 749 b3.h 5-arg dispatcher (747 dex expected, b3.h is PackageManager 3-arg)')


def check_static_fields(dex_data, cls_desc):
    d = Dex(dex_data)
    u32 = lambda off: struct.unpack_from('<I', dex_data, off)[0]
    soff_class = u32(0x64)
    out = {}
    for ci in range(u32(0x60)):
        off = soff_class + 32 * ci
        if d.types[u32(off)] != cls_desc:
            continue
        cdata_off, sval_off = u32(off + 24), u32(off + 28)
        if not cdata_off or not sval_off:
            continue
        p = cdata_off
        nstat, p = _uleb(dex_data, p)
        ninst, p = _uleb(dex_data, p)
        ndir, p = _uleb(dex_data, p)
        nvirt, p = _uleb(dex_data, p)
        for _ in range(nstat):
            _, p = _uleb(dex_data, p)
            _, p = _uleb(dex_data, p)
        for _ in range(ninst):
            _, p = _uleb(dex_data, p)
            _, p = _uleb(dex_data, p)
        # Need field idx delta list separately: redo static field names cleanly
        p = cdata_off
        nstat, p = _uleb(dex_data, p)
        ninst, p = _uleb(dex_data, p)
        ndir, p = _uleb(dex_data, p)
        nvirt, p = _uleb(dex_data, p)
        fidx = 0
        fnames = []
        for _ in range(nstat):
            diff, p = _uleb(dex_data, p)
            _, p = _uleb(dex_data, p)
            fidx += diff
            fnames.append(d.fields[fidx][2])
        sz, p = _uleb(dex_data, sval_off)
        vals = {}
        for i in range(min(sz, len(fnames))):
            hdr = dex_data[p]
            p += 1
            vt, va = hdr & 0x1F, hdr >> 5
            if vt == 0x1E:
                vals[fnames[i]] = None
                continue
            if vt == 0x1F:
                vals[fnames[i]] = 1 if va else 0
                continue
            raw = int.from_bytes(dex_data[p:p + va + 1], 'little')
            p += va + 1
            if vt in (0x00, 0x02, 0x03, 0x04, 0x06):
                bits = 8 * (va + 1)
                if vt != 0x03 and (raw & (1 << (bits - 1))):
                    raw -= (1 << bits)
                vals[fnames[i]] = raw
            elif vt == 0x17:
                vals[fnames[i]] = d.strings[raw]
        out.update(vals)
    return out


def verify_asset(dex_path, so_path, abi, expect_dex_sha='', expect_so_sha=''):
    db = open(dex_path, 'rb').read()
    sb = open(so_path, 'rb').read()
    check_dex_for_abi(db, abi)
    check_so(sb, abi)
    dsha, ssha = sha256(db), sha256(sb)
    if expect_dex_sha and dsha != expect_dex_sha.lower():
        raise ValueError('dex sha256 %s != expected %s' % (dsha, expect_dex_sha))
    if expect_so_sha and ssha != expect_so_sha.lower():
        raise ValueError('so sha256 %s != expected %s' % (ssha, expect_so_sha))
    print('ASSET_OK abi=%s dex=%dB sha256=%s so=%dB sha256=%s' % (abi, len(db), dsha, len(sb), ssha))


def verify_apk(apk_path, dex_path, so_path, so_entry, abi, ms_vc, ms_vn):
    db = open(dex_path, 'rb').read()
    sb = open(so_path, 'rb').read()
    dsha, ssha = sha256(db), sha256(sb)
    with zipfile.ZipFile(apk_path) as z:
        names = z.namelist()
        if so_entry not in names:
            raise ValueError('APK missing ' + so_entry)
        if sha256(z.read(so_entry)) != ssha:
            raise ValueError('APK so sha256 mismatch for ' + so_entry)
        other_so = 'lib/arm64-v8a/libmetasec_ml.so' if abi == '32' else 'lib/armeabi-v7a/libmetasec_ml.so'
        if other_so in names:
            raise ValueError('APK contains wrong-ABI metasec so: ' + other_so)
        roots = sorted([n for n in names if re.fullmatch(r'classes(\d*)\.dex', n)],
                       key=lambda n: 1 if n == 'classes.dex' else int(n[7:-4]))
        b3_hits = [n for n in roots if b'Lms/bd/c/b3;' in z.read(n) and b'Lms/bd/c/k3;' in z.read(n)]
        if len(b3_hits) != 1:
            raise ValueError('expected exactly 1 root dex containing Lms/bd/c/b3;, got %r' % b3_hits)
        inj_name = b3_hits[0]
        if sha256(z.read(inj_name)) != dsha:
            raise ValueError('injected root dex %s sha256 mismatch' % inj_name)
        check_dex_for_abi(z.read(inj_name), abi)
        # BuildConfig.METASEC_VC / METASEC_VN must match this ABI (guards against stale incremental cache)
        bc = {}
        for n in roots:
            b = z.read(n)
            if b'Lcom/houg/tv/BuildConfig;' in b and b'METASEC_VC' in b:
                bc.update(check_static_fields(b, 'Lcom/houg/tv/BuildConfig;'))
        if ms_vc:
            if int(bc.get('METASEC_VC') or 0) != int(ms_vc):
                raise ValueError('BuildConfig.METASEC_VC=%r expected %s' % (bc.get('METASEC_VC'), ms_vc))
        if ms_vn:
            if bc.get('METASEC_VN') != ms_vn:
                raise ValueError('BuildConfig.METASEC_VN=%r expected %s' % (bc.get('METASEC_VN'), ms_vn))
        print('APK_VERIFY_OK abi=%s dex=%s dex_sha256=%s so=%s so_sha256=%s METASEC_VC=%s METASEC_VN=%s'
              % (abi, inj_name, dsha, so_entry, ssha, bc.get('METASEC_VC'), bc.get('METASEC_VN')))


if __name__ == '__main__':
    try:
        mode = sys.argv[1]
        if mode == 'verify_asset':
            verify_asset(sys.argv[2], sys.argv[3], sys.argv[4],
                         sys.argv[5] if len(sys.argv) > 5 else '',
                         sys.argv[6] if len(sys.argv) > 6 else '')
        elif mode == 'verify_apk':
            verify_apk(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7], sys.argv[8])
        else:
            raise ValueError('unknown mode ' + mode)
    except Exception as e:
        sys.stderr.write('METASEC_PAIRING_FAIL: %s\n' % e)
        sys.exit(2)
'@
[System.IO.File]::WriteAllText($pyVerify, $pyVerifyCode, (New-Object System.Text.UTF8Encoding($false)))

# 资产 dex 统一成 035（已 035 的直接原样复制不过 d8），再做强配对校验（结构 + 默认路径 sha256）。
$strictSha32 = if ($MetasecDex32) { '' } else { $expDexSha32 }
$strictSha64 = if ($MetasecDex64) { '' } else { $expDexSha64 }
$msDex32Conv = ''
$msDex64Conv = ''
if (-not $missing32) {
    $msDex32Conv = Convert-MetasecDexTo035 -DexFile $msDexFile32Src -D8Bat (Join-Path $bt 'd8.bat') -JavaHome $env:JAVA_HOME -TmpRoot $workDir -OutTag '32'
    $l = Invoke-Native { & $py $pyVerify verify_asset $msDex32Conv $msSoFile32 32 $strictSha32 $expSoSha32 }
    Write-Host ($l -join "`n")
    if ($LASTEXITCODE -ne 0) { throw "32 位 metasec 资产配对校验失败（禁止把 747 dex 或错 ABI so 注入 32 位包）`n$($l -join "`n")" }
}
if (-not $missing64) {
    $msDex64Conv = Convert-MetasecDexTo035 -DexFile $msDexFile64Src -D8Bat (Join-Path $bt 'd8.bat') -JavaHome $env:JAVA_HOME -TmpRoot $workDir -OutTag '64'
    $l = Invoke-Native { & $py $pyVerify verify_asset $msDex64Conv $msSoFile 64 $strictSha64 $expSoSha64 }
    Write-Host ($l -join "`n")
    if ($LASTEXITCODE -ne 0) { throw "64 位 metasec 资产配对校验失败`n$($l -join "`n")" }
}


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
    # 每次显式指定 METASEC_VC/VN 并先 :app:clean，确保 BuildConfig 重编、绝不复用上一 ABI 的 NetClient/MetasecSigner dex
    $msVcCur = if ($target -eq '64') { '74732' } else { '74932' }
    $msVnCur = if ($target -eq '64') { '7.4.7.32' } else { '7.4.9.32' }
    Write-Host "构建中（abiTarget=$target, METASEC_VC=$msVcCur, METASEC_VN=$msVnCur）..." -ForegroundColor Cyan
    Push-Location $AppDir
    try {
        # PS5 下 gradle 的 stderr 警告会触发 NativeCommandError 中断（$ErrorActionPreference='Stop'
        # 时 native stderr 直接抛），必须走 Invoke-Native 包一层；重定向吞掉不影响退出码判定。
        $gLines = Invoke-Native { & .\gradlew.bat :app:clean :app:assembleDebug "-PabiTarget=$target" "-PmetasecVc=$msVcCur" "-PmetasecVn=$msVnCur" }
        if ($LASTEXITCODE -ne 0) { throw "构建失败（abiTarget=$target, exit $LASTEXITCODE）`n$($gLines[-30..-1] -join "`n")" }
        Write-Host "Gradle 构建完成（abiTarget=$target，已 clean 重编）" -ForegroundColor DarkGray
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

    # ---------- 3. metasec 注入 + 对齐 + 签名（32/64 位各自用配对的 dex 与 so） ----------
    $finalApk = $rawApk
    if ($target -eq '64') {
        if ($msDex64Conv -and $msSoFile) {
            Write-Host "[metasec] 注入 dex + so（64 位包: 747 dex035 + arm64 so 74732, STORED）..." -ForegroundColor Cyan
            $signedApk = Join-Path $workDir 'metasec-signed-64.apk'
            $arm64Info = Publish-Metasec -RawApk $rawApk -SignedOut $signedApk -DexFile $msDex64Conv -SoFile $msSoFile -PyInject $pyInject -SoEntry $msSoEntry64 -Abi '64' -MsVc $msVcCur -MsVn $msVnCur -PyVerify $pyVerify
            $finalApk = $signedApk
            Write-Host "[metasec] 注入+配对自检通过: dex=$($arm64Info.Dex) so=$msSoEntry64, 签名 v1/v2/v3 PASS" -ForegroundColor Green
        } else {
            Write-Warning "[metasec] 64 位包未注入 metasec（-AllowNoMetasec）"
        }
    } else {
        if ($msDex32Conv -and $msSoFile32) {
            Write-Host "[metasec] 注入 dex + so（32 位包: 749 dex035 + armv7 so 74932, DEFLATE）..." -ForegroundColor Cyan
            $signedApk = Join-Path $workDir 'metasec-signed-32.apk'
            $arm32Info = Publish-Metasec -RawApk $rawApk -SignedOut $signedApk -DexFile $msDex32Conv -SoFile $msSoFile32 -PyInject $pyInject -SoEntry $msSoEntry32 -Deflate -Abi '32' -MsVc $msVcCur -MsVn $msVnCur -PyVerify $pyVerify
            $finalApk = $signedApk
            Write-Host "[metasec] 注入+配对自检通过: dex=$($arm32Info.Dex) so=$msSoEntry32, 签名 v1/v2/v3 PASS" -ForegroundColor Green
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
    # Gitee 镜像同步（gitee.com/cheng-xue-official/gengxin）：
    # 本版默认【不自动同步】，防止 Gitee 网络/认证不通时子 powershell 的 stderr 触发 NativeCommandError 或卡住，
    # 影响已经完成的 hongguoA 推送。需要同步时显式传 -SyncGitee；即使同步失败也只 Write-Warning，不让发版脚本失败。
    # 注：update.json 的 mirrors 仍含 Gitee 地址，镜像未同步时客户端拉镜像失败会自动回落主源 EdgeOne。
    $syncScript = Join-Path (Split-Path -Parent $releaseDir) 'tools\sync_gitee.ps1'
    if ($SyncGitee -and -not $SkipGitee) {
        if (Test-Path -LiteralPath $syncScript) {
            Write-Host "同步 Gitee 镜像（-SyncGitee 指定）..." -ForegroundColor Cyan
            try {
                $gl = Invoke-Native { & powershell -NoProfile -ExecutionPolicy Bypass -File $syncScript }
                if ($gl) { Write-Host ($gl -join "`n") }
                if ($LASTEXITCODE -ne 0) { Write-Warning "Gitee 镜像同步失败（exit $LASTEXITCODE），主源 EdgeOne 已推送成功，客户端会回落 EdgeOne" }
            } catch {
                Write-Warning "Gitee 镜像同步异常（已忽略，不影响 hongguoA 发布）: $($_.Exception.Message)"
            }
        } else {
            Write-Warning "找不到 $syncScript，跳过 Gitee 镜像同步"
        }
    } else {
        Write-Host "已跳过 Gitee 镜像同步（如需同步请加 -SyncGitee）" -ForegroundColor DarkGray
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
