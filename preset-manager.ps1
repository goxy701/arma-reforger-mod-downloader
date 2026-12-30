. (Join-Path $PSScriptRoot 'preset-scenarios.ps1')

function Get-PresetAddon($Directory) {
  $project = Get-Item -LiteralPath (Join-Path $Directory.FullName 'addon.gproj') -ErrorAction SilentlyContinue
  if (!$project -or $project.PSIsContainer) {
    $project = Get-ChildItem -LiteralPath $Directory.FullName -Filter '*.gproj' -File | Sort-Object Name | Select-Object -First 1
  }
  $contents = if ($project) { [IO.File]::ReadAllText($project.FullName) } else { '' }
  $id = [regex]::Match($contents, '(?m)^\s*GUID\s+"([0-9a-fA-F]{16})"').Groups[1].Value
  $suffix = [regex]::Match($Directory.Name, '(?:^|_)([0-9a-fA-F]{16})$').Groups[1].Value
  if (!$id) { $id = $suffix }
  $id = Test-ModId $id
  if (!$id -or ($suffix -and $suffix -ne $id)) { return }

  $revision = $null
  $selectedComplete = $true
  $metaPath = Join-Path $Directory.FullName 'meta'
  $meta = $null
  if ([IO.File]::Exists($metaPath)) {
    try { $meta = ([IO.File]::ReadAllText($metaPath) | ConvertFrom-Json -ErrorAction Stop).meta }
    catch { return } # A malformed Workshop download cannot be launched safely.
    $selected = [int]$meta.selectedRev
    if ($selected -ge 0 -and $selected -lt @($meta.versions).Count) { $revision = $meta.versions[$selected] }
  }
  if ($revision.package) {
    if (!(Test-AddonComplete $Directory.FullName)) {
      $revision = Find-CompleteAlternateAddon $Directory.FullName
      if (!$revision) { return }
      $selectedComplete = $false
    }
  } elseif (!$project -or !(Get-ChildItem -LiteralPath $Directory.FullName -Filter '*.pak' -File | Select-Object -First 1)) { return }

  $name = [regex]::Match($contents, '(?m)^\s*TITLE\s+"([^"\r\n]+)"').Groups[1].Value
  if (!$name) { $name = if ($meta.name) { $meta.name } else { $Directory.Name -replace '_[0-9a-fA-F]{16}$', '' } }
  $dependencies = [regex]::Match($contents, '(?ms)^\s*Dependencies\s*\{([^}]*)\}')
  $ids = if ($dependencies.Success) {
    [regex]::Matches($dependencies.Groups[1].Value, '"([0-9a-fA-F]{16})"') | ForEach-Object { $_.Groups[1].Value }
  } else { $revision.dependencies | ForEach-Object { if ($_ -is [string]) { $_ } elseif ($_.id) { $_.id } else { $_.guid } } }
  [pscustomobject]@{ id = $id; name = $name; author = [string]$meta.author; version = [string]$revision.version; directory = $Directory.FullName
    dependencies = @($ids | ForEach-Object { Test-ModId $_ } | Where-Object { $_ } | Select-Object -Unique)
    known = [bool]($project -or ($revision -and $revision.PSObject.Properties['dependencies'])); selectedComplete = $selectedComplete }
}

function Get-PresetInventory([string]$Extra) {
  $paths = @((Get-ClientAddons $DsProfile), (Get-DefaultAddons $DsProfile), $Extra) | Where-Object { $_ } | Select-Object -Unique
  $inventory = @{}
  foreach ($path in $paths) {
    $directories = @(Get-AddonDirectories $path | Sort-Object Name)
    if ($path -eq $Extra -and [IO.Directory]::Exists($path)) { $directories = @([IO.DirectoryInfo]::new($path)) + $directories }
    foreach ($directory in $directories) {
      try { $addon = Get-PresetAddon $directory }
      catch { Write-Host "Could not inspect addon $($directory.Name): $($_.Exception.Message)"; continue }
      if ($addon -and (!$inventory.ContainsKey($addon.id) -or ($addon.selectedComplete -and !$inventory[$addon.id].selectedComplete))) {
        $inventory[$addon.id] = $addon
      }
    }
  }
  $inventory
}

function Get-PresetGraph($Roots, [hashtable]$Inventory, $Workshop) {
  $entries = @{}
  foreach ($entry in $Workshop) { if ($entry.id) { $entries[$entry.id] = $entry } }
  foreach ($entry in $Roots) {
    if (!$entries.ContainsKey($entry.id)) { $entries[$entry.id] = $entry }
  }
  $explicit = @{}
  foreach ($root in $Roots) { $explicit[$root.id] = $root }
  $graph = @{ rows = [Collections.Generic.List[object]]::new(); nodes = @{}; visiting = @{}; cycles = $false }
  function Visit-PresetAddon([string]$Id) {
    if ($Id -in $script:builtInAddonIds -or $graph.nodes[$Id]) { return }
    if ($graph.visiting[$Id]) { $graph.cycles = $true; return }
    if ($graph.visiting.Count -ge 128 -or $graph.nodes.Count -ge 2000) { throw 'This preset has too many nested dependencies to resolve safely.' }
    $graph.visiting[$Id] = $true
    $addon = $Inventory[$Id]
    $entry = $entries[$Id]
    $root = $explicit[$Id]
    $details = if ($addon.known) { $addon } else { $entry }
    $dependencies = @($details.dependencies | ForEach-Object { Test-ModId $_ } | Where-Object { $_ -and $_ -notin $script:builtInAddonIds } | Select-Object -Unique)
    foreach ($dep in $dependencies) { Visit-PresetAddon $dep }
    $name = if ($root.name) { $root.name } elseif ($entry.name) { $entry.name } elseif ($addon.name) { $addon.name } else { $Id }
    $author = if ($entry.author) { [string]$entry.author } else { [string]$addon.author }
    $node = [pscustomobject]@{ id = $Id; name = $name; author = $author; installed = [bool]$addon; explicit = [bool]$root
      known = [bool]$details.known; dependencies = $dependencies
      version = [string]$addon.version; source = [string]$root.source; size = [double]$entry.size
      queueable = [bool]($entry.workshop -or $root.source -eq 'server') }
    $graph.nodes[$Id] = $node
    $graph.rows.Add($node)
    [void]$graph.visiting.Remove($Id)
  }
  foreach ($root in $Roots) { Visit-PresetAddon $root.id }
  $graph
}

function Get-PresetRemoval($Preset, $Graph, [hashtable]$Inventory, [string]$Target) {
  if (!$Graph.nodes[$Target]) { throw 'This mod is no longer in the preset.' }
  $disabled = @{ $Target = $true }
  do {
    $size = $disabled.Count
    foreach ($node in $Graph.rows) {
      foreach ($dep in $node.dependencies) {
        if ($disabled[$dep]) { $disabled[$node.id] = $true; break }
      }
    }
  } while ($disabled.Count -ne $size)
  $remaining = @($Preset.mods | Where-Object { !$disabled[$_.id] })
  $after = Get-PresetGraph $remaining $Inventory $Preset.workshop
  @{ remaining = $remaining; affected = @($Graph.rows | Where-Object { !$after.nodes[$_.id] }) }
}

function Get-PresetStore([ref]$Recovery, [switch]$PreserveInvalid) {
  $path = Join-Path $Data 'custom-presets.json'
  $options = @{}
  if ($Recovery) { $options.Recovery = $Recovery }
  Read-Json $path ([pscustomobject]@{ presets = @() }) @options -PreserveInvalid:$PreserveInvalid -Validate {
    param($store)
    $store -is [pscustomobject] -and $store.presets -is [array]
  }
}

function Get-ModProtection($Servers) {
  $lists = Get-LockedServerModIds $Servers
  $inventories = @{}
  foreach ($preset in (Get-PresetStore -PreserveInvalid).presets) {
    if ($preset.locked -ne $true) { continue }
    if ($preset.mods -isnot [array] -or @($preset.mods | Where-Object { !(Test-ModId $_.id) }).Count -or
        ($null -ne $preset.lockedModIds -and ($preset.lockedModIds -isnot [array] -or
          @($preset.lockedModIds | Where-Object { !(Test-ModId $_) }).Count))) {
      throw 'Cannot read a locked preset. Check custom-presets.json.'
    }
    $folder = [string]$preset.folder
    if (!$inventories.ContainsKey($folder)) { $inventories[$folder] = Get-PresetInventory $folder }
    # A dependency may only become known after an incomplete mod finishes downloading.
    $graph = Get-PresetGraph $preset.mods $inventories[$folder] $preset.workshop
    foreach ($id in @($preset.lockedModIds) + @($preset.mods.id) + @($graph.rows.ToArray().id)) {
      $id = Test-ModId $id
      if ($id) { $lists[$id] = $true }
    }
  }
  $individual = @(Get-IndividualModLocks)
  $all = $lists.Clone()
  foreach ($id in $individual) { $all[$id] = $true }
  @{ lists = $lists; individual = $individual; all = $all }
}

function ConvertTo-PresetName([string]$Name) {
  $label = $Name.Trim()
  if (!$label -or $label.Length -gt 60 -or $label -match '[\x00-\x1f]') { throw 'Enter a preset name between 1 and 60 characters.' }
  $label
}

function Confirm-AvailablePresetName($State, [string]$Name, [string]$Id) {
  if ($State.presets | Where-Object { $_.id -ne $Id -and $_.name -eq $Name } | Select-Object -First 1) {
    throw 'A saved preset already uses this name.'
  }
}

function Get-PresetServer([string]$Id, [switch]$Live, [switch]$Refresh) {
  if (!$Id) { throw 'This preset was not copied from a server.' }
  if (!$Live) {
    $server = $serverList | Where-Object id -eq $Id | Select-Object -First 1
    if ($server) { return $server }
  }
  $server = Get-Detail $Id -AllowEmpty -Refresh:$Refresh
  if ($server.passwordProtected -or (!($server.mods | Select-Object -First 1) -and (!$server.online -or $null -eq $server.modCount -or $server.modCount -ne 0))) {
    throw 'This server has no public mod list right now.'
  }
  $server
}

function Get-PresetServerRoots($Server, $Preset) {
  $saved = @{}
  foreach ($mod in $Preset.mods) { if ($mod.source -eq 'manual') { $saved[$mod.id] = $true; $mod } }
  foreach ($mod in $Server.mods) {
    $id = Test-ModId $mod.id
    if (!$id -or $saved[$id] -or $id -in $Preset.excluded -or $id -in $script:builtInAddonIds) { continue }
    $saved[$id] = $true
    [pscustomobject]@{ id = $id; name = [string]$mod.name; source = 'server'; size = [double]$(if ($mod.size) { $mod.size } else { $mod.e }) }
  }
}

function Add-PresetWorkshop($Preset, [string]$Id) {
  $details = Get-WorkshopModForAdd $Id -TimeoutSec 5
  if (!$details.name -or (Test-ModId $details.id) -ne $Id -or $details.private) {
    throw 'Workshop did not return a public mod for this ID. For a local mod, choose its folder.'
  }
  $records = @{}
  foreach ($entry in $Preset.workshop) { if ($entry.id) { $records[$entry.id] = $entry } }
  $pending = [Collections.Generic.Queue[string]]::new()
  $pending.Enqueue($Id)
  $records[$Id] = [pscustomobject]@{ id = $Id; name = $details.name; author = [string]$details.author; size = [double]$details.size; workshop = $true; known = $false; dependencies = @() }
  $deadline = [datetime]::UtcNow.AddSeconds(6)
  $lookups = 0
  while ($pending.Count -and $lookups -lt 16 -and [datetime]::UtcNow -lt $deadline) {
    $current = $pending.Dequeue()
    $lookups++
    try {
      if ($current -eq $Id -and $details.dependencies -is [array]) { $reported = $details.dependencies }
      else {
        $result = Get-DirectoryResponse "mods/$current/dependencies" 90 -TimeoutSec 3
        if (!$result.data -or $result.data.dependencies -isnot [array]) { continue }
        $reported = $result.data.dependencies
      }
      $ids = foreach ($dep in ($reported | Select-Object -First 500)) {
        $depId = Test-ModId $dep.id
        if (!$depId -or $depId -in $script:builtInAddonIds) { continue }
        $depId
        if (!$records.ContainsKey($depId)) {
          $records[$depId] = [pscustomobject]@{ id = $depId; name = $dep.name; author = [string]$dep.author; size = [double]$dep.size; workshop = $true; known = $false; dependencies = @() }
          $pending.Enqueue($depId)
        }
      }
      $records[$current].dependencies = @($ids | Select-Object -Unique)
      $records[$current].known = $reported.Count -le 500
    } catch { Write-Host "Preset dependency lookup failed for $current`: $($_.Exception.Message)" }
  }
  $Preset.workshop = @($records.Values)
  [string]$details.name
}

function Get-PlanKey([string]$Revision, $Rows) {
  $text = $Revision + ':' + (ConvertTo-Json -InputObject @($Rows) -Depth 5 -Compress)
  $hash = [Security.Cryptography.SHA256]::Create()
  try { [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-', '') }
  finally { $hash.Dispose() }
}

function Get-PresetDetails($Preset, [hashtable]$Inventory, $Graph) {
  @{ id = $Preset.id; name = $Preset.name; mods = @($Graph.rows.ToArray()); folder = $Preset.folder
    locked = ($Preset.locked -eq $true)
    serverId = $Preset.serverId; serverName = $Preset.serverName; exportedName = $Preset.exportedName; cycles = $Graph.cycles
    installed = @($Inventory.Values | Sort-Object name,id | Select-Object id,name,author); revision = $Preset.revision }
}

function Get-PresetFolder([string]$Folder, [switch]$GameFolder) {
  if (!$Folder) { return '' }
  if (($IsLinux -and !$Folder.StartsWith('/')) -or (!$IsLinux -and $Folder -notmatch '^[a-zA-Z]:[\\/]') -or
      $Folder -match '^[\\/]{2}|[\x00-\x1f"]') { throw 'Choose an absolute local folder without quotes.' }
  if (!$GameFolder -and $Folder.Contains(',')) { throw 'Choose an addons folder without commas.' }
  $folderPath = Get-NormalizedFilePath $Folder
  if (![IO.Directory]::Exists($folderPath)) { throw 'The selected folder is unavailable.' }
  $folderPath
}

function ConvertTo-PresetGamePath([string]$Path, [switch]$DirectoryList) {
  if ($Path -match '[\x00-\x1f"]' -or ($DirectoryList -and $Path.Contains(','))) {
    throw 'A folder path contains a character that Reforger cannot accept in its launch options.'
  }
  if ($IsLinux) { $Path = 'Z:' + $Path.Replace('/', '\') }
  if ($Path.EndsWith('\')) { $Path += '.' }
  $Path
}

function Get-PresetMissingMods($Graph) {
  $Graph.rows | Where-Object { !$_.installed }
}

function Get-GameDownloadArguments([switch]$Local) {
  if ($Local) {
    $profile = Get-GameProfile
    if ($profile) { '-profile'; ConvertTo-PresetGamePath $profile }
    $root = Split-Path -Parent (Get-ClientAddons $DsProfile)
    '-addonDownloadDir'; ConvertTo-PresetGamePath $root
  } elseif ($env:RFMM_DOWNLOAD_ROOT) {
    '-addonDownloadDir'; ConvertTo-PresetGamePath $env:RFMM_DOWNLOAD_ROOT
  }
}

function Get-PresetLaunchArguments($Graph, [hashtable]$Inventory, [switch]$Local) {
  $blocking = @(Get-PresetMissingMods $Graph)
  if ($blocking.Count) { throw 'Install the missing mods before playing this preset.' }
  if ($Graph.cycles) { throw 'This preset has a circular dependency. Fix the mods before launching it.' }
  if (!$Graph.rows.Count) { throw 'Add a mod to this preset before launching it.' }
  $arguments = @('-addons', ($Graph.rows.id -join ','))
  $dirs = @($Graph.rows | ForEach-Object { Split-Path -Parent $Inventory[$_.id].directory } | Select-Object -Unique)
  if ($Local -or $env:RFMM_DOWNLOAD_ROOT) {
    $downloadAddons = Get-ClientAddons $DsProfile
    $dirs = @($dirs | Where-Object { if ($IsLinux) { $_ -cne $downloadAddons } else { $_ -ne $downloadAddons } })
  }
  if ($dirs.Count) {
    $dirs = @($dirs | ForEach-Object { ConvertTo-PresetGamePath $_ -DirectoryList })
    $arguments += @('-addonsDir', ($dirs -join ','))
  }
  if (!$Local) { '-applaunch'; '1874880' }
  $arguments + @(Get-GameDownloadArguments -Local:$Local)
}

function Test-GameClient([string]$Executable) {
  ([IO.Path]::IsPathRooted($Executable) -and $Executable -notmatch '[\x00-\x1f"]' -and
    [IO.Path]::GetFileName($Executable) -in 'ArmaReforger.exe','ArmaReforgerSteam.exe' -and
    (Test-EngineInstallation $Executable) -and (!$IsLinux -or (Test-WindowsEngineImage $Executable)))
}

function Set-GameClient([string]$Folder) {
  $executable = ''
  if ($Folder) {
    $folderPath = Get-PresetFolder $Folder -GameFolder
    $executable = @('ArmaReforger.exe', 'ArmaReforgerSteam.exe') | ForEach-Object { Join-Path $folderPath $_ } |
      Where-Object { Test-GameClient $_ } | Select-Object -First 1
    if (!$executable) { throw 'Choose the Arma Reforger game folder containing the game executable and its addons.' }
  }
  Save-Json @{ executable = $executable } $GameClientFile
  $script:localGameExecutable = $executable
}

function Start-LocalReforger([string[]]$GameArguments) {
  $executable = $script:localGameExecutable
  if (!(Test-GameClient $executable)) { throw 'The selected game is unavailable. Choose its folder again in App settings.' }
  $working = Split-Path -Parent $executable
  if ($IsLinux) {
    $wine = Get-Command wine -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (!$wine) { throw 'Install Wine to open the selected Windows game.' }
    $GameArguments = @($executable) + $GameArguments
    $executable = $wine.Source
  }
  $commandLine = ($GameArguments | ForEach-Object { '"' + $_ + '"' }) -join ' '
  if ($commandLine.Length -gt 30000) { throw 'This preset is too large to pass to the game. Use Save to game and select it in Workshop.' }
  if ($IsLinux) {
    Start-Process -FilePath $executable -WorkingDirectory $working -ArgumentList $commandLine -RedirectStandardInput '/dev/null' `
      -RedirectStandardOutput (Join-Path $Data 'preset-launch.out.log') -RedirectStandardError (Join-Path $Data 'preset-launch.err.log')
  } else {
    Start-Process -FilePath $executable -WorkingDirectory $working -ArgumentList $commandLine
  }
}

function Get-PresetScenarioDirectories($Graph, [hashtable]$Inventory) {
  $directories = @{}
  foreach ($mod in $Graph.rows) {
    if ($mod.installed) {
      $directories[$mod.id] = $Inventory[$mod.id].directory
    }
  }
  $directories
}

function Start-PresetGame($Graph, [hashtable]$Inventory) {
  Assert-ReforgerClientClosed
  $local = [bool]$script:localGameExecutable
  $arguments = @(Get-PresetLaunchArguments $Graph $Inventory -Local:$local)
  if ($local) {
    $scenarios = Sync-PresetScenarioCatalogs $Graph.rows (Get-PresetScenarioDirectories $Graph $Inventory) -Summary
    Assert-ReforgerClientClosed
    Start-LocalReforger $arguments
    return 'Opening Arma Reforger with this preset.' + $scenarios.warning
  }
  $words = @($arguments | ForEach-Object { '"' + $_ + '"' })
  if (($words -join ' ').Length -gt 30000) { throw 'This preset is too large for the Steam launch command. Save it to the game and select it in Workshop.' }
  if ($IsLinux) {
    $steam = Get-Command steam -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $flatpak = Get-Command flatpak -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $flatpakSteam = (Get-GameProfile) -like '*/.var/app/com.valvesoftware.Steam/*'
    if ($flatpak -and ($flatpakSteam -or !$steam)) {
      $executable = $flatpak.Source
      $words = @('run','com.valvesoftware.Steam') + $words
    } elseif ($steam) { $executable = $steam.Source }
    else { throw 'Steam was not found. Install Steam and open Reforger once before playing a preset.' }
    # Keep Steam's output out of the worker protocol.
  } else {
    $steam = (Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam' -Name SteamExe -ErrorAction SilentlyContinue).SteamExe
    if (!$steam -or ![IO.File]::Exists($steam)) { throw 'Steam was not found. Install Steam and open Reforger once before playing a preset.' }
    $executable = $steam
  }
  $scenarios = Sync-PresetScenarioCatalogs $Graph.rows (Get-PresetScenarioDirectories $Graph $Inventory) -Summary
  Assert-ReforgerClientClosed
  if ($IsLinux) {
    Start-Process -FilePath $executable -ArgumentList ($words -join ' ') -RedirectStandardInput '/dev/null' `
      -RedirectStandardOutput (Join-Path $Data 'preset-launch.out.log') -RedirectStandardError (Join-Path $Data 'preset-launch.err.log')
  } else { Start-Process -FilePath $executable -ArgumentList ($words -join ' ') }
  'Opening Arma Reforger in Steam with this preset.' + $scenarios.warning
}

function Add-MissingPresetDownloads($Graph) {
  $missing = @(Get-PresetMissingMods $Graph)
  if (!$missing.Count) { throw 'All mods required by this preset are installed.' }
  $deadline = [datetime]::UtcNow.AddSeconds(8)
  $entries = [Collections.Generic.List[object]]::new()
  $unavailable = [Collections.Generic.List[string]]::new()
  foreach ($mod in $missing) {
    $name = $mod.name
    $size = [double]$mod.size
    if (!$mod.queueable) {
      $item = $null
      try {
        if ([datetime]::UtcNow -lt $deadline) { $item = (Invoke-WorkshopApi -Uri "$ApiBase/mods/$($mod.id)" -Headers $ApiH -TimeoutSec 3).mod }
      } catch { Write-Host "Could not look up missing preset mod $($mod.id): $($_.Exception.Message)" }
      if (!$item.name -or (Test-ModId $item.id) -ne $mod.id -or $item.private) {
        $unavailable.Add($(if ($name -eq $mod.id) { $name } else { "$name ($($mod.id))" }))
        continue
      }
      $name = $item.name
      $size = [double]$item.size
    }
    $entries.Add(@{ id = $mod.id; name = $name; size = $size; sizeKnown = $size -gt 0 })
  }
  $unavailableText = ''
  if ($unavailable.Count) {
    $labels = ($unavailable | Select-Object -First 3) -join ', '
    if ($unavailable.Count -gt 3) { $labels += " and $($unavailable.Count - 3) more" }
    $unavailableText = "Workshop could not verify: $labels. Check your connection or choose the folder containing those mods."
  }
  if (!$entries.Count) { throw $unavailableText }
  $result = Add-QueuedMods @($entries | ForEach-Object { ConvertTo-ServerQueueMod $_ })
  Merge-NewWorkshopSizes $entries
  $message = if ($result.count) { "Queued $($result.count) preset mods$($result.note)." } else { 'Those mods are already queued.' }
  if ($unavailableText) { $message += " $unavailableText" }
  @{ msg = $message }
}

function Invoke-CustomPreset($Query, [switch]$Read) {
  $action = [string]$Query['action']
  $id = [string]$Query['id']
  if ($id -and $id -cnotmatch '\A[0-9a-f]{32}\z') { throw 'Invalid preset ID.' }
  $backup = $null
  $state = Get-PresetStore ([ref]$backup)
  $warning = if ($backup) { "The saved presets file was invalid. Its backup is $backup. The preset list is empty." }
  if ($Read -and !$id) {
    $choices = @{ presets = @($state.presets | Sort-Object name | Select-Object id,name,serverId,locked,revision)
      servers = @($serverList | Sort-Object name | Select-Object id,name) }
    if ($warning) { $choices.warning = $warning }
    return $choices
  }
  $preset = $state.presets | Where-Object id -eq $id | Select-Object -First 1
  if (!$preset -and ($Read -or $action -ne 'create')) {
    if ($warning) { throw $warning }
    throw 'Preset not found.'
  }
  if ($action -eq 'create' -and !$Read) {
    if (@($state.presets).Count -ge 100) { throw 'There are already 100 saved presets.' }
    $server = if ($Query['server']) { Get-PresetServer $Query['server'] -Live:($Query['live'] -eq '1') }
    $name = $Query['name']
    if (!$name -and $server) { $name = ([string]$server.name -split '\|')[0].Trim(); $name = $name.Substring(0, [Math]::Min(60, $name.Length)).Trim() }
    $name = ConvertTo-PresetName $name
    Confirm-AvailablePresetName $state $name ''
    $preset = [pscustomobject]@{ id = [guid]::NewGuid().ToString('N'); name = $name
      serverId = [string]$server.id; serverName = [string]$server.name; mods = @(); excluded = @(); workshop = @(); folder = ''; exportedName = ''; revision = '' }
    if ($server) { $preset.mods = @(Get-PresetServerRoots $server $preset) }
    if (@($preset.mods).Count -gt 500) { throw 'This server has more than 500 mods. The preset was not created.' }
    $state.presets = @($state.presets) + $preset
  }
  if ($Read) {
    $inventory = Get-PresetInventory $preset.folder
    return Get-PresetDetails $preset $inventory (Get-PresetGraph $preset.mods $inventory $preset.workshop)
  }
  if ($action -notin 'create','remove-preview','sync-preview' -and $Query['revision'] -ne $preset.revision) {
    throw 'This preset changed. Reload it before making another change.'
  }
  if ($preset.locked -eq $true -and $action -in 'delete','add','remove','remove-preview','sync','sync-preview','folder') {
    throw 'Unlock this preset before editing its mod list, changing its addons folder, or deleting it.'
  }
  if ($action -eq 'delete') {
    $state.presets = @($state.presets | Where-Object id -ne $id)
    Save-Json $state (Join-Path $Data 'custom-presets.json') 8
    return @{ msg = 'Preset deleted from the manager.' }
  }
  $inventory = Get-PresetInventory $preset.folder
  $graph = if ($action -in 'remove-preview','remove','queue','export','play','launch-options') { Get-PresetGraph $preset.mods $inventory $preset.workshop }
  $message = $null
  $autoInstall = $null
  switch ($action) {
    'create' { $message = if ($warning) { "$warning Preset created." } else { 'Preset created.' } }
    'lock' {
      $locked = $Query['locked']
      if ($locked -notin 'true','false') { throw 'Choose whether to lock or unlock the preset.' }
      $preset | Add-Member -NotePropertyName locked -NotePropertyValue ($locked -eq 'true') -Force
      $message = if ($preset.locked) { 'Preset locked.' } else { 'Preset unlocked.' }
    }
    'rename' {
      $name = ConvertTo-PresetName $Query['name']
      Confirm-AvailablePresetName $state $name $id
      $preset.name = $name
      $message = 'Preset renamed.'
    }
    'folder' { $preset.folder = Get-PresetFolder $Query['folder']; $inventory = Get-PresetInventory $preset.folder; $message = 'Addon folder updated.' }
    'add' {
      $modId = Test-ModId $Query['mod']
      if (!$modId -or $modId -in $script:builtInAddonIds) { throw 'Enter a 16-character Workshop mod ID.' }
      if ($modId -in $preset.mods.id) { throw 'This mod is already enabled in the preset.' }
      if (@($preset.mods).Count -ge 500) { throw 'This preset already has 500 selected mods.' }
      $addon = $inventory[$modId]
      $name = if ($addon) { $addon.name } else { Add-PresetWorkshop $preset $modId }
      $newMod = [pscustomobject]@{ id = $modId; name = $name; source = 'manual' }
      $preset.mods = @($preset.mods) + $newMod
      $preset.excluded = @($preset.excluded | Where-Object { $_ -ne $modId })
      if (!$addon) { $autoInstall = Get-PresetGraph @($newMod) $inventory $preset.workshop }
      $message = 'Mod enabled in this preset.'
    }
    { $_ -in 'remove-preview','remove' } {
      $modId = Test-ModId $Query['mod']
      if (!$modId) { throw 'Invalid mod ID.' }
      $plan = Get-PresetRemoval $preset $graph $inventory $modId
      $key = Get-PlanKey $preset.revision @($modId, @($plan.affected.id))
      if ($action -eq 'remove-preview') {
        return @{ affected = @($plan.affected | Select-Object id,name); key = $key; complete = @($graph.rows | Where-Object { !$_.known }).Count -eq 0 }
      }
      if ($Query['key'] -cne $key) { throw 'The dependency list changed. Review the removal again.' }
      $preset.excluded = @(@($preset.excluded) + @($preset.mods | Where-Object { $_.source -eq 'server' -and $_.id -in $plan.affected.id } | ForEach-Object id) | Select-Object -Unique)
      $preset.mods = $plan.remaining
      $count = $plan.affected.Count
      $label = if ($count -eq 1) { 'mod' } else { 'mods' }
      $message = "Disabled $count $label in this preset."
    }
    { $_ -in 'sync-preview','sync' } {
      $server = Get-PresetServer $preset.serverId -Live -Refresh:($action -eq 'sync-preview')
      $latest = @(Get-PresetServerRoots $server $preset)
      if ($latest.Count -gt 500) { throw 'The updated list would exceed 500 mods.' }
      $before = @{}; $after = @{}
      foreach ($mod in $preset.mods) { $before[$mod.id] = $mod }
      foreach ($mod in $latest) { $after[$mod.id] = $mod }
      $changes = @($latest | Where-Object { !$before[$_.id] } | ForEach-Object {
        @{ name = $_.name; change = 'Added' }
      }) + @($preset.mods | Where-Object { !$after[$_.id] } | ForEach-Object { @{ name = $_.name; change = 'Removed' } })
      $key = Get-PlanKey $preset.revision $latest
      if ($action -eq 'sync-preview') { return @{ changes = $changes; key = $key } }
      if ($Query['key'] -cne $key) { throw 'The tracked server list changed. Review it again.' }
      $preset.mods = $latest
      $preset.serverName = [string]$server.name
      $message = 'Preset updated from the server list.'
    }
    'queue' { return Add-MissingPresetDownloads $graph }
    'export' {
      if ($graph.cycles) { throw 'This preset has a circular dependency. Fix the mods before saving it to the game.' }
      $mods = @($graph.rows | Select-Object id,name)
      $out = & (Join-Path $PSScriptRoot 'make-preset.ps1') -ModList $mods -PresetId $preset.id -Name $preset.name -PreviousName $preset.exportedName `
        -ScenarioDirectories (Get-PresetScenarioDirectories $graph $inventory) -Summary
      $preset.exportedName = $preset.name
      $message = ($out | Out-String).Trim()
      if (Get-PresetMissingMods $graph) { $message += ' Install the missing mods before playing.' }
    }
    'play' { return @{ msg = Start-PresetGame $graph $inventory } }
    'launch-options' {
      Assert-ReforgerClientClosed
      $arguments = @(Get-PresetLaunchArguments $graph $inventory -Local)
      $scenarios = Sync-PresetScenarioCatalogs $graph.rows (Get-PresetScenarioDirectories $graph $inventory) -Summary
      return @{
        arguments = ($arguments | ForEach-Object { '"' + $_ + '"' }) -join ' '
        msg = 'Add these arguments to your game launcher.' + $scenarios.warning
      }
    }
    default { throw 'Unknown preset action.' }
  }
  $preset.revision = [guid]::NewGuid().ToString('N')
  $resolved = Get-PresetGraph $preset.mods $inventory $preset.workshop
  $details = Get-PresetDetails $preset $inventory $resolved
  if ($action -eq 'lock') {
    $ids = @(if ($preset.locked) { $resolved.rows | ForEach-Object id })
    $preset | Add-Member -NotePropertyName lockedModIds -NotePropertyValue $ids -Force
    $lock = Lock-WorkshopState $Data
    try { Save-Json $state (Join-Path $Data 'custom-presets.json') 8 }
    finally { Unlock-WorkshopState $lock }
  } else { Save-Json $state (Join-Path $Data 'custom-presets.json') 8 }
  if ($autoInstall.cycles) {
    $message += ' Workshop reports a circular dependency. Review the preset before downloading.'
  } elseif ($autoInstall) {
    $autoInstall.rows = @($autoInstall.rows | ForEach-Object { $resolved.nodes[$_.id] })
    try {
      $download = Add-MissingPresetDownloads $autoInstall
      $message += ' ' + $download.msg
    } catch { $message += " Could not queue the download: $($_.Exception.Message)" }
  }
  @{ msg = $message; preset = $details }
}
