# test_windows_logic.ps1 - Pruebas de la logica interna de setup.ps1 ejecutables
# en cualquier plataforma con PowerShell 7 (CI incluido). Extrae las funciones por
# AST para probar el texto real que se distribuye, sin ejecutar la instalacion.
#
# Uso:  pwsh -NoProfile -File tests/test_windows_logic.ps1

$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$SetupPath = Join-Path $RepoRoot "setup.ps1"
# Funciones compartidas por setup.ps1 y los modulos opcionales (modulos/*.ps1)
$LibPath = Join-Path $RepoRoot "lib/instalador.ps1"
$Fail = 0

function Get-FunctionFromScript {
    param([string]$Path, [string]$Name)
    $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$errs)
    if ($errs) { throw "Errores de parseo en $Path" }
    $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true) |
        Select-Object -First 1
    if (-not $fn) { throw "Funcion '$Name' no encontrada en $Path" }
    return $fn.Extent.Text
}

function Assert-True {
    param([string]$Desc, [bool]$Condition)
    if ($Condition) { Write-Host "OK: $Desc" }
    else { Write-Host "FALLA: $Desc"; $script:Fail++ }
}

# ============================================================
# 0. Los scripts del instalador parsean sin errores (base, lib y modulos)
# ============================================================
foreach ($rel in @("setup.ps1", "install.ps1", "lib/instalador.ps1", "modulos/compiladores.ps1", "modulos/vscode.ps1", "herramientas/construir-imagenes.ps1")) {
    $parseErrs = $null
    [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot $rel), [ref]$null, [ref]$parseErrs) | Out-Null
    Assert-True "$rel parsea sin errores" (-not $parseErrs)
    foreach ($e in @($parseErrs)) { if ($e) { Write-Host "   $($e.Extent.StartLineNumber): $($e.Message)" } }
}

# La base no instala el compilador ni VS Code: eso queda en los modulos
$setupText = Get-Content -Raw (Join-Path $RepoRoot "setup.ps1")
Assert-True "setup.ps1 no instala packages-compiladores.txt" (-not ($setupText -match 'packages-compiladores\.txt"\)'))
Assert-True "setup.ps1 no descarga VS Code" (-not ($setupText -match 'win32-x64-archive'))
Assert-True "setup.ps1 no usa pacman (git viene de MinGit)" (-not ($setupText -match 'Invoke-PacmanWithRetry -'))
Assert-True "modulos/vscode.ps1 descarga VS Code" ((Get-Content -Raw (Join-Path $RepoRoot "modulos/vscode.ps1")) -match 'win32-x64-archive')
# El marcador de VS Code se invalida antes de las extensiones y se recrea despues de todas:
# una extension que falla en una actualizacion no puede dejar el marcador viejo
$vscodeTexto = Get-Content -Raw (Join-Path $RepoRoot "modulos/vscode.ps1")
$iBorra = $vscodeTexto.IndexOf('Remove-Item -Path (Join-Path $portableRoot ".vscode_complete")')
$iBucle = $vscodeTexto.IndexOf('foreach ($ext in $extensions)')
$iCrea = $vscodeTexto.IndexOf('Set-Content -Path (Join-Path $portableRoot ".vscode_complete")')
Assert-True "vscode: el marcador se borra antes de instalar extensiones y se crea despues" ($iBorra -ge 0 -and $iBorra -lt $iBucle -and $iBucle -lt $iCrea)

# La ventana no desaparece al terminar: install.ps1 corre con iex en la consola del usuario,
# donde 'exit' la cerraria; setup.ps1 atiende cualquier error con un trap que espera.
$installAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot "install.ps1"), [ref]$null, [ref]$null)
$exits = $installAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true)
Assert-True "install.ps1 no usa exit (cerraria la ventana del usuario)" (@($exits).Count -eq 0)
$setupAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot "setup.ps1"), [ref]$null, [ref]$null)
$traps = $setupAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.TrapStatementAst] }, $false)
Assert-True "setup.ps1 tiene un trap que muestra el error y espera" (@($traps).Count -ge 1)

. ([scriptblock]::Create((Get-FunctionFromScript -Path $LibPath -Name "Wait-AntesDeCerrar")))
$prevCI = $env:CI
try {
    $env:CI = "true"
    $salida = (& { Wait-AntesDeCerrar -ConError -Mensaje "aviso de prueba" } 6>&1) | Out-String
    Assert-True "Wait-AntesDeCerrar no bloquea en CI y muestra el error y el aviso" ($salida -match "errores" -and $salida -match "aviso de prueba")
    $env:CI = $null
    $salida = (& { Wait-AntesDeCerrar -Yes } 6>&1) | Out-String
    Assert-True "Wait-AntesDeCerrar no bloquea con -Yes" ($salida -notmatch "errores")
} finally {
    $env:CI = $prevCI
}

# Imagenes precompiladas: la base no trae los marcadores que setup.ps1 completa en la maquina
# del usuario, y Get-ImagenRelease resuelve tag y URLs desde la API (aca, simulada).
$libTexto = Get-Content -Raw $LibPath
$componentesAst = [System.Management.Automation.Language.Parser]::ParseInput($libTexto, [ref]$null, [ref]$null).FindAll({ param($n)
    $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$ComponentesImagenBase' }, $true) | Select-Object -First 1
$ComponentesImagenBase = & ([scriptblock]::Create($componentesAst.Right.Extent.Text))
Assert-True "la imagen base trae msys64, mingit, python y wezterm" (@("msys64", "mingit", "python", "wezterm" | Where-Object { $ComponentesImagenBase -contains $_ }).Count -eq 4)
Assert-True "la imagen base no trae .install_complete ni .msys_complete" (-not ($ComponentesImagenBase -contains ".install_complete") -and -not ($ComponentesImagenBase -contains ".msys_complete"))

$RepoImagenes = "INGCOM-UNRN/entorno"
. ([scriptblock]::Create((Get-FunctionFromScript -Path $LibPath -Name "Get-ImagenRelease")))
function Get-GitHubApiCached { param([string]$Url)
    $script:urlConsultada = $Url
    return [pscustomobject]@{ tag_name = "v9.9.9"; assets = @(
        [pscustomobject]@{ name = "entorno-base-windows-x64.zip"; browser_download_url = "https://x/v9.9.9/entorno-base-windows-x64.zip" },
        [pscustomobject]@{ name = "SHA256SUMS"; browser_download_url = "https://x/v9.9.9/SHA256SUMS" }) }
}
$rel = Get-ImagenRelease
Assert-True "sin tag consulta el ultimo release" ($script:urlConsultada -match "/releases/latest$")
Assert-True "devuelve el tag y las URLs por nombre" ($rel.Tag -eq "v9.9.9" -and $rel.Assets["entorno-base-windows-x64.zip"] -match "entorno-base")
$null = Get-ImagenRelease -Tag "v1.2.0"
Assert-True "con tag consulta ese release" ($script:urlConsultada -match "/releases/tags/v1\.2\.0$")
Remove-Item Function:\Get-GitHubApiCached

# Invoke-EliminadosCapa: aplica la lista de la capa de compiladores y la borra
$ListaEliminadosCapa = "msys64/var/lib/p1-entorno/capa-compiladores-eliminados.txt"
. ([scriptblock]::Create((Get-FunctionFromScript -Path $LibPath -Name "Invoke-EliminadosCapa")))
$capa = Join-Path ([System.IO.Path]::GetTempPath()) ("capa-" + [guid]::NewGuid().ToString("N"))
try {
    $viejo = Join-Path $capa "msys64/var/lib/pacman/local/zlib-1.0"
    New-Item -ItemType Directory -Force -Path $viejo | Out-Null
    Set-Content (Join-Path $viejo "desc") "x"
    Set-Content (Join-Path $viejo "files") "x"
    Set-Content (Join-Path $capa "afuera.txt") "no se toca"
    New-Item -ItemType Directory -Force -Path (Join-Path $capa "msys64/var/lib/p1-entorno") | Out-Null
    Set-Content (Join-Path $capa $ListaEliminadosCapa) @(
        "msys64/var/lib/pacman/local/zlib-1.0/desc", "msys64/var/lib/pacman/local/zlib-1.0/files",
        "afuera.txt", "msys64/../afuera.txt")
    $n = Invoke-EliminadosCapa -PortableRoot $capa
    Assert-True "eliminados: borra los archivos listados dentro de msys64" ($n -eq 2)
    Assert-True "eliminados: quita la carpeta que queda vacia (registro de pacman)" (-not (Test-Path $viejo))
    Assert-True "eliminados: ignora rutas fuera de msys64 o con .." (Test-Path (Join-Path $capa "afuera.txt"))
    Assert-True "eliminados: la lista se borra despues de aplicarla" (-not (Test-Path (Join-Path $capa $ListaEliminadosCapa)))
    Assert-True "eliminados: sin lista no hace nada" ((Invoke-EliminadosCapa -PortableRoot $capa) -eq 0)
} finally {
    Remove-Item -Recurse -Force $capa -ErrorAction SilentlyContinue
}

# ============================================================
# 1. Invoke-DownloadWithRetry: reintentos uniformes de descargas
# ============================================================
. ([scriptblock]::Create((Get-FunctionFromScript -Path $LibPath -Name "Invoke-DownloadWithRetry")))

$work = Join-Path ([System.IO.Path]::GetTempPath()) ("dlretry-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $work | Out-Null

try {
    # Caso A: falla dos veces y al tercer intento descarga
    $script:calls = 0
    function Invoke-WebRequest { param([string]$Uri, [string]$OutFile, [switch]$UseBasicParsing, [int]$TimeoutSec)
        $script:calls++
        if ($script:calls -lt 3) { throw "red inestable simulada" }
        Set-Content -Path $OutFile -Value "contenido"
    }
    $target = Join-Path $work "a.bin"
    Invoke-DownloadWithRetry -Url "https://ejemplo/a" -OutFile $target -DelaySeconds 0
    Assert-True "descarga con 2 fallos previos termina OK tras 3 intentos" ((Test-Path $target) -and $script:calls -eq 3)

    # Caso B: falla siempre -> propaga el error agotando MaxAttempts
    $script:calls = 0
    function Invoke-WebRequest { param([string]$Uri, [string]$OutFile, [switch]$UseBasicParsing, [int]$TimeoutSec)
        $script:calls++
        throw "sin red simulada"
    }
    $propagated = $false
    try { Invoke-DownloadWithRetry -Url "https://ejemplo/b" -OutFile (Join-Path $work "b.bin") -MaxAttempts 4 -DelaySeconds 0 } catch { $propagated = $true }
    Assert-True "error propagado tras agotar los intentos configurados" ($propagated -and $script:calls -eq 4)

    # Caso C: exito al primer intento no reintenta
    $script:calls = 0
    function Invoke-WebRequest { param([string]$Uri, [string]$OutFile, [switch]$UseBasicParsing, [int]$TimeoutSec)
        $script:calls++
        Set-Content -Path $OutFile -Value "ok"
    }
    Invoke-DownloadWithRetry -Url "https://ejemplo/c" -OutFile (Join-Path $work "c.bin")
    Assert-True "exito inmediato consume un unico intento" ($script:calls -eq 1)
} finally {
    Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}

# ============================================================
# 2. Get-GitHubApiCached: cache de respuestas de la API de GitHub
# ============================================================
$envRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("apicache-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $envRoot | Out-Null
$descargasDir = Join-Path $envRoot "descargas"
. ([scriptblock]::Create((Get-FunctionFromScript -Path $LibPath -Name "Get-GitHubApiCached")))

try {
    $script:apiCalls = 0
    function Invoke-RestMethod { param([string]$Uri, [switch]$UseBasicParsing, [int]$TimeoutSec)
        if ($env:API_DOWN -eq "1") { throw "(red caida simulada)" }
        $script:apiCalls++
        [pscustomobject]@{ url = $Uri; tag_name = "v-simulada"; assets = @([pscustomobject]@{ name = "x.zip"; browser_download_url = "https://ejemplo/x.zip" }) }
    }

    $r1 = Get-GitHubApiCached -Url "https://api.github.com/repos/demo/demo/releases/latest"
    Assert-True "primera consulta va a la API" ($script:apiCalls -eq 1)

    $null = Get-GitHubApiCached -Url "https://api.github.com/repos/demo/demo/releases/latest"
    Assert-True "segunda consulta se sirve desde cache sin red" ($script:apiCalls -eq 1)

    # Cache vencida + API caida -> sirve copia local
    $stamp = Get-ChildItem (Join-Path $descargasDir "api_cache") -Filter *.stamp | Select-Object -First 1
    Set-Content $stamp.FullName -Value ([datetimeoffset]::UtcNow.AddHours(-48).ToString("o"))
    $env:API_DOWN = "1"
    $r3 = Get-GitHubApiCached -Url "https://api.github.com/repos/demo/demo/releases/latest"
    Assert-True "con API caida sirve la cache aunque este vencida" ($null -ne $r3 -and $r3.tag_name -eq "v-simulada")

    # Sin cache + API caida -> propaga
    $propagated = $false
    try { Get-GitHubApiCached -Url "https://api.github.com/repos/otro/otro/releases/latest" } catch { $propagated = $true }
    Assert-True "sin cache disponible propaga el error original" $propagated

    # Round-trip JSON preserva estructuras anidadas
    $env:API_DOWN = "0"
    $assetUrl = ($r1.assets | Select-Object -First 1).browser_download_url
    Assert-True "el round-trip JSON conserva assets anidados" ($assetUrl -eq "https://ejemplo/x.zip")
} finally {
    $env:API_DOWN = $null
    Remove-Item -Recurse -Force $envRoot -ErrorAction SilentlyContinue
}

# ============================================================
# 3. Select-PacmanMirrorByLatency: espejo regional por latencia
# ============================================================
. ([scriptblock]::Create((Get-FunctionFromScript -Path $LibPath -Name "Select-PacmanMirrorByLatency")))

$msysFake = Join-Path ([System.IO.Path]::GetTempPath()) ("mirror-" + [guid]::NewGuid().ToString("N"))
$pacmand = Join-Path $msysFake "etc\pacman.d"
New-Item -ItemType Directory -Force -Path $pacmand | Out-Null
foreach ($f in @("mirrorlist.msys","mirrorlist.ucrt64","mirrorlist.mingw64","mirrorlist.clang64")) {
    Set-Content (Join-Path $pacmand $f) -Value @(
        "##",
        "## Official mirrors",
        "##",
        "Server = https://repo.msys2.org/mingw/ucrt64/"
    )
}

try {
    # Modo normal: ufro.caido gana utexas; el servidor elegido queda primero con subruta correcta
    $script:down = @("https://mirror.ufro.cl/msys2")
    function Invoke-WebRequest { param([string]$Uri, [string]$Method, [switch]$UseBasicParsing, [int]$TimeoutSec)
        foreach ($d in $script:down) { if ($Uri.StartsWith($d)) { throw "timeout simulado" } }
        if ($Uri.StartsWith("https://mirror.ufro.cl")) { Start-Sleep -Milliseconds 1 }
        elseif ($Uri.StartsWith("https://mirrors.utexas.edu")) { Start-Sleep -Milliseconds 10 }
        elseif ($Uri.StartsWith("https://repo.msys2.org")) { Start-Sleep -Milliseconds 35 }
        else { Start-Sleep -Milliseconds 60 }
        return $null
    }
    $chosen = Select-PacmanMirrorByLatency -MsysDir $msysFake
    $mlUcrt = Get-Content (Join-Path $pacmand "mirrorlist.ucrt64") -Raw
    Assert-True "elige el espejo mas rapido que responde" ($chosen -eq "https://mirrors.utexas.edu/msys2")
    Assert-True "configura la subruta mingw/ucrt64 en su mirrorlist" ($mlUcrt -match [regex]::Escape("Server = https://mirrors.utexas.edu/msys2/mingw/ucrt64/"))

    # Segunda corrida con ganador distinto: sin marcadores duplicados, anterior como respaldo
    $script:down = @()
    $chosen2 = Select-PacmanMirrorByLatency -MsysDir $msysFake
    $lines = Get-Content (Join-Path $pacmand "mirrorlist.ucrt64")
    $markers = @($lines | Where-Object { $_ -match "Espejo seleccionado automaticamente" }).Count
    Assert-True "corridas repetidas no duplican el marcador" ($markers -eq 1)
    Assert-True "la segunda corrida reemplaza al ganador" ($chosen2 -eq "https://mirror.ufro.cl/msys2")
    Assert-True "el espejo anterior queda como respaldo" ([bool]($lines | Where-Object { $_ -match "utexas" }))

    # Todos caidos: devuelve $null y no modifica archivos
    $before = Get-Content (Join-Path $pacmand "mirrorlist.msys") -Raw
    $script:down = @("https://mirror.ufro.cl/msys2", "https://repo.msys2.org", "https://mirrors.utexas.edu/msys2", "https://mirrors.ocf.berkeley.edu/msys2")
    $none = Select-PacmanMirrorByLatency -MsysDir $msysFake
    $after = Get-Content (Join-Path $pacmand "mirrorlist.msys") -Raw
    Assert-True "con todos los espejos caidos devuelve null" ($null -eq $none)
    Assert-True "con todos los espejos caidos no toca las mirrorlists" ($before -eq $after)
} finally {
    Remove-Item -Recurse -Force $msysFake -ErrorAction SilentlyContinue
}

# ============================================================
# 4. Get-Pinned: resolucion del manifiesto versions.json
# ============================================================
. ([scriptblock]::Create((Get-FunctionFromScript -Path $LibPath -Name "Get-Pinned")))

$script:pinnedVersions = [pscustomobject]@{
    canal   = "2026-c1"
    vscode  = "  https://ejemplo/vscode.zip  "
    gh      = $null
}
Assert-True "pin de cadena se devuelve recortado" ((Get-Pinned 'vscode') -eq "https://ejemplo/vscode.zip")
Assert-True "pin en null devuelve null" ($null -eq (Get-Pinned 'gh'))
Assert-True "clave inexistente devuelve null" ($null -eq (Get-Pinned 'wezterm'))

$script:pinnedVersions = $null
Assert-True "sin manifiesto todo devuelve null" ($null -eq (Get-Pinned 'msys2'))

$script:pinnedVersions = $null

# ============================================================
# 5. Get-FileNameFromUrl: nombre de archivo desde URL
# ============================================================
. ([scriptblock]::Create((Get-FunctionFromScript -Path $LibPath -Name "Get-FileNameFromUrl")))

Assert-True "toma el ultimo segmento con extension valida" `
    ((Get-FileNameFromUrl -Url "https://ejemplo/descargas/msys2-base.sfx.exe" -DefaultName "x") -eq "msys2-base.sfx.exe")
Assert-True "descarta query string" `
    ((Get-FileNameFromUrl -Url "https://ejemplo/code.zip?ts=123" -DefaultName "x") -eq "code.zip")
Assert-True "extension desconocida usa el default" `
    ((Get-FileNameFromUrl -Url "https://ejemplo/download" -DefaultName "fallback.zip") -eq "fallback.zip")
Assert-True "URL vacia usa el default" `
    ((Get-FileNameFromUrl -Url "" -DefaultName "vacio.tar.gz") -eq "vacio.tar.gz")

# ============================================================
# 6. Test-IsDirectHomePath: prevenir instalacion directa en HOME
# ============================================================
. ([scriptblock]::Create((Get-FunctionFromScript -Path $SetupPath -Name "Test-IsDirectHomePath")))

$currentHome = if ($HOME) { $HOME } elseif ($env:USERPROFILE) { $env:USERPROFILE } else { [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::UserProfile) }

Assert-True "detecta instalacion directa en HOME exacto" (Test-IsDirectHomePath -Path $currentHome)
Assert-True "detecta instalacion con separador final" (Test-IsDirectHomePath -Path ($currentHome + [System.IO.Path]::DirectorySeparatorChar))
Assert-True "detecta tilde (~)" (Test-IsDirectHomePath -Path "~")
Assert-True "permite instalacion en subcarpeta de HOME" (-not (Test-IsDirectHomePath -Path (Join-Path $currentHome "entorno")))
Assert-True "permite instalacion en ruta externa" (-not (Test-IsDirectHomePath -Path ([System.IO.Path]::GetTempPath())))
Assert-True "ruta vacia devuelve false" (-not (Test-IsDirectHomePath -Path ""))

# ============================================================
# N. Assert-ReleaseSha256: integridad de jonesy y ripley.pyz (Ola 11)
# ============================================================
. ([scriptblock]::Create((Get-FunctionFromScript -Path $LibPath -Name "Assert-ReleaseSha256")))

$work = Join-Path ([System.IO.Path]::GetTempPath()) ("sha-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    # El "release": un directorio local; la descarga simulada copia de ahi.
    $release = Join-Path $work "release"
    New-Item -ItemType Directory -Path $release | Out-Null
    function Invoke-DownloadWithRetry { param([string]$Url, [string]$OutFile)
        $origen = Join-Path $script:release ($Url.Substring($Url.LastIndexOf('/') + 1))
        if (-not (Test-Path $origen)) { throw "404 simulado" }
        Copy-Item -Path $origen -Destination $OutFile -Force
    }
    $script:release = $release
    $artefacto = Join-Path $work "ripley.pyz"
    Set-Content -Path $artefacto -Value "zipapp de prueba" -NoNewline
    $hash = (Get-FileHash -Path $artefacto -Algorithm SHA256).Hash.ToLower()
    Set-Content -Path (Join-Path $release "SHA256SUMS") -Value "$hash  ripley.pyz`n0000  otro.zip"
    $url = "https://github.com/x/ripley/releases/latest/download/ripley.pyz"

    $ok = $true
    try { Assert-ReleaseSha256 -Path $artefacto -Url $url } catch { $ok = $false }
    Assert-True "sha256: la suma del SHA256SUMS del release coincide" $ok

    Add-Content -Path $artefacto -Value "alterado"
    $msg = ""
    try { Assert-ReleaseSha256 -Path $artefacto -Url $url } catch { $msg = "$_" }
    Assert-True "sha256: un archivo alterado lanza el error con la esperada y la descargada" ($msg -match "no coincide" -and $msg -match $hash)

    $msg = ""
    try { Assert-ReleaseSha256 -Path $artefacto -Url "https://github.com/x/jonesy/releases/download/v1/jonesy.zip" } catch { $msg = "$_" }
    Assert-True "sha256: sin la linea del archivo en SHA256SUMS tambien falla" ($msg -match "no trae la suma")

    Remove-Item (Join-Path $release "SHA256SUMS")
    $msg = ""
    try { Assert-ReleaseSha256 -Path $artefacto -Url $url } catch { $msg = "$_" }
    Assert-True "sha256: sin SHA256SUMS publicado falla" ($msg -match "No se pudo descargar")

    $actual = (Get-FileHash -Path $artefacto -Algorithm SHA256).Hash
    $ok = $true
    try { Assert-ReleaseSha256 -Path $artefacto -Url $url -Expected $actual } catch { $ok = $false }
    Assert-True "sha256: -Expected (versions.json) reemplaza al SHA256SUMS" $ok
} finally {
    Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item Function:\Invoke-DownloadWithRetry -ErrorAction SilentlyContinue
}

# ============================================================
# Resumen
# ============================================================
if ($Fail -eq 0) {
    Write-Host ""
    Write-Host "OK: todas las pruebas de logica de setup.ps1 superadas."
    exit 0
}
Write-Host ""
Write-Host "FALLOS: $Fail verificacion(es) fallida(s)."
exit 1
