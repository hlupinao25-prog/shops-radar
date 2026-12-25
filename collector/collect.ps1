# Шопс-радар: сборщик залетевших Озон-постов из сообществ ВКонтакте.
# Ключ ВК берётся из переменной окружения VK_TOKEN (на GitHub это секрет)
# или из файла vk_token.txt рядом со скриптом.
# Сообщества радар находит сам через поиск по постам ВК. Свои сообщества
# можно добавить в communities.txt (по одной ссылке на строку).
# Результат: docs/data.json, его читает сайт.

param([string]$Out = (Join-Path (Split-Path -Parent $PSScriptRoot) 'docs/data.json'))

$ErrorActionPreference = 'Stop'
$dir = $PSScriptRoot
$token = $env:VK_TOKEN
if (-not $token) { $token = (Get-Content (Join-Path $dir 'vk_token.txt') -Raw) }
$token = $token.Trim()

$names = @()
$listFile = Join-Path $dir 'communities.txt'
if (Test-Path $listFile) {
  $names = @(Get-Content $listFile -Encoding UTF8 |
    ForEach-Object { ($_.Trim() -replace '^https?://(m\.)?vk\.(com|ru)/', '' -replace '[/?#].*$', '') } |
    Where-Object { $_ -and -not $_.StartsWith('#') })
}

$wc = New-Object System.Net.WebClient
$wc.Encoding = [System.Text.Encoding]::UTF8

function Invoke-Vk($method, $params) {
  $body = (($params.GetEnumerator() | ForEach-Object { "$($_.Key)=$([uri]::EscapeDataString([string]$_.Value))" }) -join '&') + "&access_token=$token&v=5.199"
  for ($try = 0; $try -lt 3; $try++) {
    Start-Sleep -Milliseconds 400
    $wc.Headers['Content-Type'] = 'application/x-www-form-urlencoded'
    $r = $wc.UploadString("https://api.vk.com/method/$method", $body) | ConvertFrom-Json
    if (-not $r.error) { return $r.response }
    if ($r.error.error_code -ne 6) { throw "VK $method : $($r.error.error_msg)" }
    Start-Sleep -Seconds 2   # слишком много запросов в секунду: ждём и повторяем
  }
  throw "VK $method : слишком много запросов"
}

$shopRe = 'ozon\.ru|ozon\.click|\bozon\b|озон|7704217370|интернет решения'
# Озон Блогер: короткая ссылка ozon.ru/p/... с артикулом и хвост «Информация о рекламодателях по ссылке s.ozon.ru».
# Длинная ссылка с advRef / adb-direct («Перейти на Ozon») это шопсы.
$blogRe = 'ozon\.ru/p/|s\.ozon\.ru|информация о рекламодател'
$linkRe = 'https?://[^\s"<>]*(ozon\.ru|ozon\.click)[^\s"<>]*'
# Порядок важен: берётся первая подходящая категория.
$cats = [ordered]@{
  'Шитьё и рукоделие' = '\bшить|\bшить[её]|\bшв[её]йн|\bвыкройк|\bпряж|\bвязан|\bрукодел|\bоверлок|\bнитк[иа]\b|\bткан[ьи]\b'
  'Авто и для мужчин' = '\bавто|\bавтомоб|\bмашин[уеыа]\b|\bшин[ыа]\b|\bмужск|\bдля мужчин|\bмужу\b|\bдрел|\bшуруповерт|\bинструмент|\bрыбалк'
  'Дом и сад'         = '\bсад\b|\bсадов|\bогород|\bрассад|\bсемен|\bтеплиц|\bгрядк|\bдач[аиуе]|\bкухн|\bпосуд|\bуборк|\bинтерьер|\bхранени|\bорганайзер|\bпостельн|\bполотенц|\bштор|\bковр|\bсковород|\bкастрюл|\bванн'
  'Красота и одежда'  = '\bкрем|\bкосметик|\bмакияж|\bпомад|\bтушь|\bдля волос|\bшампун|\bсыворотк|\bпарфюм|\bдух[иа]\b|\bплать|\bюбк|\bблузк|\bкофт|\bсвитер|\bджинс|\bобув|\bкроссовк|\bсапог|\bсумк|\bпальто|\bкуртк|\bпуховик|\bлегинс|\bбель[её]\b'
}

$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$errors = New-Object System.Collections.ArrayList

# 1. Находим сообщества: ищем Озон-посты за 7 дней по всему ВК.
$queries = 'озон', 'ozon', 'находки с озон', 'находки озон', 'ozon.ru', 'с озона', 'на озоне', 'артикул озон', 'Перейти на Ozon', 'озон блогер', 'Информация о рекламодателях', 's.ozon.ru', 'Арт озон'
$found = @{}
foreach ($q in $queries) {
  $from = ''
  for ($page = 0; $page -lt 5; $page++) {
    try {
      $prm = @{ q = $q; count = 200; start_time = $now - 7 * 86400 }
      if ($from) { $prm.start_from = $from }
      $r = Invoke-Vk 'newsfeed.search' $prm
    } catch { [void]$errors.Add("поиск «$q»: $($_.Exception.Message)"); break }
    foreach ($it in $r.items) {
      if ($it.owner_id -ge 0) { continue }
      $k = "$(-$it.owner_id)"; $vw = [int]$it.views.count
      if (-not $found.ContainsKey($k) -or $found[$k] -lt $vw) { $found[$k] = $vw }
    }
    if (-not $r.next_from) { break }
    $from = $r.next_from
  }
}

# 2. Размер сообществ: оставляем открытые от 50 подписчиков.
$ids = @($found.Keys) + $names
$groups = @()
for ($i = 0; $i -lt $ids.Count; $i += 400) {
  $chunk = ($ids[$i..([math]::Min($i + 399, $ids.Count - 1))]) -join ','
  try { $groups += @((Invoke-Vk 'groups.getById' @{ group_ids = $chunk; fields = 'members_count' }).groups) }
  catch { [void]$errors.Add("сообщества: $($_.Exception.Message)") }
}
$extra = @{}; foreach ($n in $names) { $extra[$n] = 1 }
$seen = @{}
# Маленькие сообщества тоже нужны: сортируем по тому, сколько просмотров набрал
# найденный пост на одного подписчика, так маленькие с залетевшим постом идут первыми.
$groups = @($groups | Where-Object { $_.is_closed -eq 0 -and ($_.members_count -ge 50 -or $extra.ContainsKey($_.screen_name)) } |
  Sort-Object { if ($found.ContainsKey("$($_.id)")) { - $found["$($_.id)"] / [math]::Max(100, $_.members_count) } else { 0 } } |
  Where-Object { if ($seen.ContainsKey("$($_.id)")) { $false } else { $seen["$($_.id)"] = 1; $true } } |
  Select-Object -First 500)
"Нашла сообществ: $($found.Count), проверяю: $($groups.Count)"

# 3. Стены сообществ: по 4 за один запрос (execute).
$res = New-Object System.Collections.ArrayList
$okGroups = 0
for ($i = 0; $i -lt $groups.Count; $i += 4) {
  $batch = @($groups[$i..([math]::Min($i + 3, $groups.Count - 1))])
  $code = 'var r=[];' + (($batch | ForEach-Object { "r.push(API.wall.get({`"owner_id`":-$($_.id),`"count`":100}));" }) -join '') + 'return r;'
  try { $walls = @(Invoke-Vk 'execute' @{ code = $code }) }
  catch {
    # ответ слишком большой: берём стены этой пачки по одной
    $walls = @($batch | ForEach-Object { try { Invoke-Vk 'wall.get' @{ owner_id = - $_.id; count = 100 } } catch { $null } })
  }
  for ($j = 0; $j -lt $batch.Count; $j++) {
    $g = $batch[$j]; $wall = $walls[$j]
    if (-not $wall -or -not $wall.items) { continue }
    $okGroups++
    # Клипы: сравниваем просмотры клипа с обычными клипами этого сообщества.
    $clips = @($wall.items | Where-Object { -not $_.is_pinned -and ($now - $_.date) -le 30 * 86400 } | ForEach-Object {
      $cv = @($_.attachments | Where-Object { $_.type -eq 'video' -and $_.video.type -eq 'short_video' } | Select-Object -First 1)
      if ($cv) { [pscustomobject]@{ p = $_; v = $cv[0].video } } })
    $cvs = @($clips | ForEach-Object { [int]$_.v.views } | Sort-Object)
    if ($cvs.Count -ge 3) {
      $cmed = [math]::Max(1, $cvs[[int][math]::Floor($cvs.Count / 2)])
      foreach ($c in $clips) {
        $cs = [math]::Round([int]$c.v.views / $cmed, 2)
        if ($cs -lt 1.5 -or [int]$c.v.views -lt 300) { continue }
        $img = @($c.v.image | Where-Object { $_.width -ge 400 } | Sort-Object width | Select-Object -First 1)
        if (-not $img) { $img = @($c.v.image | Sort-Object width -Descending | Select-Object -First 1) }
        $ct = ((@([string]$c.p.text, [string]$c.v.title, [string]$c.v.description) | Where-Object { $_.Trim() } | Select-Object -First 1) -replace '\s+', ' ')
        if ($ct.Length -gt 280) { $ct = $ct.Substring(0, 280) + '…' }
        $cat = 'Другое'; $low = $ct.ToLower()
        foreach ($k in $cats.Keys) { if ($low -match $cats[$k]) { $cat = $k; break } }
        $cblob = [string]$c.p.text + ' ' + [string]$c.v.description
        $cprod = ''; if ($cblob -match $linkRe) { $cprod = $Matches[0] }
        [void]$res.Add([ordered]@{
          group = $g.name; groupUrl = "https://vk.com/$($g.screen_name)"; members = [int]$g.members_count
          url = "https://vk.com/clip$($c.v.owner_id)_$($c.v.id)"; product = $cprod
          photo = $(if ($img -and $img[0].url -match '^https://') { $img[0].url } else { '' }); text = $ct
          date = [int64]$c.p.date; views = [int]$c.v.views; likes = [int]$c.v.likes.count
          reposts = [int]$c.v.reposts.count; comments = [int]$c.v.comments
          median = [int]$cmed; score = $cs; category = $cat; kind = 'clips'; dur = [int]$c.v.duration
        })
      }
    }
    $items =@($wall.items | Where-Object { -not $_.is_pinned -and $_.views -and ($now - $_.date) -le 30 * 86400 })
    $v = @($items | ForEach-Object { [int]$_.views.count } | Sort-Object)
    if ($v.Count -lt 3) { continue }
    $median = [math]::Max(1, $v[[int][math]::Floor($v.Count / 2)])
    foreach ($p in $items) {
      $blob = [string]$p.text + ' ' + (($p.copy_history | ForEach-Object { [string]$_.text }) -join ' ') + ' ' + (($p.attachments | Where-Object { $_.type -eq 'link' } | ForEach-Object { $_.link.url + ' ' + $_.link.title }) -join ' ')
      if ($blob -notmatch $shopRe) { continue }
      $kind = if ($blob -match $blogRe -and $blob -notmatch 'advref=|adb-direct') { 'blogger' } else { 'shops' }
      if ($blob -match 'wildberries\.ru|wb\.ru|wildberries|вайлдберриз' -and $blob -notmatch $linkRe) { continue }   # только Озон
      $score = [math]::Round($p.views.count / $median, 2)
      if ($score -lt 1.5) { continue }
      $product = ''
      if ($blob -match $linkRe) { $product = $Matches[0] }
      $photo = ''
      # настоящее фото поста, иначе обложка видео (превью ссылок пропускаем: там логотип магазина)
      $att = @($p.attachments | Where-Object { $_.type -eq 'photo' } | Select-Object -First 1)
      if (-not $att) { $att = @($p.attachments | Where-Object { $_.type -eq 'video' -and $_.video.image } | Select-Object -First 1) }
      if ($att) {
        $sizes = if ($att[0].type -eq 'photo') { $att[0].photo.sizes } else { $att[0].video.image }
        $best = @($sizes | Where-Object { $_.width -ge 400 } | Sort-Object width | Select-Object -First 1)
        if (-not $best) { $best = @($sizes | Sort-Object width -Descending | Select-Object -First 1) }
        if ($best -and $best[0].url -match '^https://') { $photo = $best[0].url }
      }
      $low = $blob.ToLower()
      $cat = 'Другое'
      foreach ($k in $cats.Keys) { if ($low -match $cats[$k]) { $cat = $k; break } }
      $text = ([string]$p.text -replace '\s+', ' ').Trim()
      if ($text.Length -gt 280) { $text = $text.Substring(0, 280) + '…' }
      [void]$res.Add([ordered]@{
        group = $g.name; groupUrl = "https://vk.com/$($g.screen_name)"; members = [int]$g.members_count
        url = "https://vk.com/wall$(-$g.id)_$($p.id)"; product = $product; photo = $photo; text = $text
        date = [int64]$p.date; views = [int]$p.views.count; likes = [int]$p.likes.count
        reposts = [int]$p.reposts.count; comments = [int]$p.comments.count
        median = [int]$median; score = $score; category = $cat; kind = $kind
      })
    }
  }
  "Проверено сообществ: $([math]::Min($i + 4, $groups.Count)) из $($groups.Count)"
}

$dup = @{}
$sorted = @($res | Sort-Object { - $_.score } | Where-Object {
  $k = ($_.text -replace '[^\p{L}\p{N}]', '').ToLower(); if ($k.Length -gt 80) { $k = $k.Substring(0, 80) }
  if (-not $k -or -not $dup.ContainsKey($k)) { if ($k) { $dup[$k] = 1 }; $true } else { $false } })
# Клипов много: оставляем 1500 самых залетевших, чтобы сайт грузился быстро.
$nc = 0
$sorted = @($sorted | Where-Object { if ($_.kind -ne 'clips') { $true } else { $nc++; $nc -le 1500 } })
$data = [ordered]@{ lastRun = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); groups = $okGroups; posts = $sorted }
New-Item -ItemType Directory -Force (Split-Path -Parent $Out) | Out-Null
[IO.File]::WriteAllText($Out, (ConvertTo-Json $data -Depth 5 -Compress), (New-Object System.Text.UTF8Encoding($false)))
"Готово. Сообществ: $okGroups, шопсов: $($sorted.Count), залетели (x3+): $(@($sorted | Where-Object { $_.score -ge 3 }).Count)"
if ($errors.Count) { 'Ошибки:'; $errors }
