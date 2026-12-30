# DatabaseFunctions.ps1
# Functions for interacting with GOG Galaxy SQLite database
# Updated: August 3, 2025 - Enhanced SQL queries for PlayTasks integration and improved error handling

function Initialize-SQLiteConnection {
    <#
    .SYNOPSIS
        Initializes and returns a SQLite connection for the GOG Galaxy database.
    
    .DESCRIPTION
        Attempts to load the SQLite assembly and establish a connection to the GOG Galaxy database.
        First tries to use the PowerShell SQLite module, then falls back to NuGet package if needed.
    
    .PARAMETER GogGalaxyDb
        Path to the GOG Galaxy database file. If not specified, uses the default location.
    
    .EXAMPLE
        $connection = Initialize-SQLiteConnection
        # Use the connection...
        $connection.Close()
    #>
    [CmdletBinding()]
    param(
        [string]$GogGalaxyDb = "$env:ProgramData\GOG.com\Galaxy\storage\galaxy-2.0.db",
        [switch]$NoInstall
    )

    try {
        # First try PowerShell module paths
        $sqliteDll = "C:\Program Files\WindowsPowerShell\Modules\SQLite\2.0\bin\x64\System.Data.SQLite.dll"
        if (-not (Test-Path $sqliteDll)) {
            $sqliteDll = "C:\Program Files\WindowsPowerShell\Modules\SQLite\2.0\bin\System.Data.SQLite.dll"
        }
        
        # Try to load SQLite assembly if found
        if (Test-Path $sqliteDll) {
            try {
                $moduleSig = Get-AuthenticodeSignature -FilePath $sqliteDll
                if ($moduleSig.Status -ne 'Valid') {
                    throw "Refusing to load System.Data.SQLite.dll from PowerShell module due to invalid Authenticode signature status: $($moduleSig.Status)"
                }
                Add-Type -Path $sqliteDll
                Write-Host "SQLite assembly loaded successfully from PowerShell module." -ForegroundColor Green
                $sqliteAssemblyLoaded = $true
            } catch {
                Write-Host "Failed to load SQLite from PowerShell module: $_" -ForegroundColor Yellow
            }
        }

        # Check if the assembly is already loaded
        $sqliteAssemblyLoaded = [System.AppDomain]::CurrentDomain.GetAssemblies() | 
            Where-Object { $_.GetName().Name -eq "System.Data.SQLite" }

        # If not loaded, try installing and loading via NuGet
        if (-not $sqliteAssemblyLoaded) {
            # Check if package is installed
            $sqlitePackageInstalled = Get-Package -Name System.Data.SQLite.Core -RequiredVersion 1.0.119 -ErrorAction SilentlyContinue

            if (-not $sqlitePackageInstalled) {
                if ($NoInstall) { throw 'SQLite dependency is missing. Install it before running a dry run.' }
                Write-Host "System.Data.SQLite package not found. Installing..." -ForegroundColor Yellow
                try {
                    # Enforce TLS 1.2 for NuGet/PSGallery downloads
                    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12

                    # Ensure NuGet provider is available
                    if (-not (Get-PackageProvider -Name NuGet -ErrorAction SilentlyContinue)) {
                        Install-PackageProvider -Name NuGet -RequiredVersion 2.8.5.208 -Force -Scope CurrentUser | Out-Null
                    }
                    
                    # Register PSGallery if not already registered
                    if (-not (Get-PSRepository -Name PSGallery -ErrorAction SilentlyContinue)) {
                        Register-PSRepository -Default | Out-Null
                    }
                    
                    # Ensure NuGet package source is explicitly registered
                    $nugetSourceUrl = 'https://www.nuget.org/api/v2'
                    $nugetSource = Get-PackageSource -ProviderName NuGet -ErrorAction SilentlyContinue |
                        Where-Object { $_.Location -eq $nugetSourceUrl -or $_.Location -eq 'https://api.nuget.org/v3/index.json' } |
                        Select-Object -First 1
                    if (-not $nugetSource) {
                        Register-PackageSource -Name 'nuget.org' -Location $nugetSourceUrl -ProviderName NuGet -Force | Out-Null
                        $nugetSourceName = 'nuget.org'
                    } else {
                        $nugetSourceName = $nugetSource.Name
                    }

                    # Install System.Data.SQLite package from pinned NuGet provider and source
                    Install-Package -Name System.Data.SQLite.Core -RequiredVersion 1.0.119 -ProviderName NuGet -Source $nugetSourceName -Force -Scope CurrentUser | Out-Null
                    $sqlitePackageInstalled = Get-Package -Name System.Data.SQLite.Core -RequiredVersion 1.0.119 -ErrorAction Stop
                    Write-Host "SQLite package installed successfully." -ForegroundColor Green
                } catch {
                    throw "Failed to install System.Data.SQLite package: $_"
                }
            }

            # Resolve and verify the assembly from the installed package instead of using deprecated LoadWithPartialName
            try {
                $packageSource = $sqlitePackageInstalled | Select-Object -First 1 -ExpandProperty Source -ErrorAction SilentlyContinue
                $packageDir = if ($packageSource) { Split-Path -Path $packageSource -Parent } else { $null }
                $resolvedDll = $null
                if ($packageDir -and (Test-Path -LiteralPath $packageDir)) {
                    $preferredTfms = if ($PSVersionTable.PSEdition -eq 'Core') {
                        @('netstandard2.1', 'netstandard2.0', 'net46')
                    } else {
                        @('net46', 'net451', 'net45', 'net40', 'netstandard2.0')
                    }
                    foreach ($tfm in $preferredTfms) {
                        $candidate = Join-Path $packageDir "lib\$tfm\System.Data.SQLite.dll"
                        if (Test-Path -LiteralPath $candidate) {
                            $resolvedDll = $candidate
                            break
                        }
                    }
                    if (-not $resolvedDll) {
                        $found = Get-ChildItem -Path $packageDir -Filter 'System.Data.SQLite.dll' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
                        if ($found) { $resolvedDll = $found.FullName }
                    }
                }
                if (-not $resolvedDll) {
                    throw "Could not locate System.Data.SQLite.dll in installed package directory."
                }
                $sig = Get-AuthenticodeSignature -FilePath $resolvedDll
                if ($sig.Status -ne 'Valid') {
                    throw "Refusing to load System.Data.SQLite.dll due to invalid Authenticode signature status: $($sig.Status)"
                }
                Add-Type -Path $resolvedDll
                Write-Host "SQLite assembly loaded successfully." -ForegroundColor Green
            } catch {
                throw "Failed to load System.Data.SQLite assembly: $_"
            }
        }

        # Verify database exists
        if (-not (Test-Path $GogGalaxyDb)) {
            throw "GOG Galaxy database not found at: $GogGalaxyDb"
        }

        # Create and return the connection
        $connectionString = "Data Source=$GogGalaxyDb;Version=3;"
        $connection = New-Object System.Data.SQLite.SQLiteConnection($connectionString)
        $connection.Open()

        return $connection
    }
    catch {
        throw "Failed to initialize SQLite connection: $_"
    }
}

function Invoke-SQLiteQuery {
    <#
    .SYNOPSIS
        Executes a SQLite query and returns the results.
    
    .DESCRIPTION
        Helper function to execute SQLite queries and handle data reader cleanup properly.
        Supports both scalar queries and those returning multiple rows.
    
    .PARAMETER Connection
        SQLite connection object returned by Initialize-SQLiteConnection.
    
    .PARAMETER Query
        SQL query to execute.
    
    .PARAMETER Parameters
        Optional hashtable of parameters to use in the query.
    
    .EXAMPLE
        $connection = Initialize-SQLiteConnection
        $results = Invoke-SQLiteQuery -Connection $connection -Query "SELECT * FROM Products"
        $connection.Close()
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [System.Data.SQLite.SQLiteConnection]$Connection,
        
        [Parameter(Mandatory=$true)]
        [string]$Query,
        
        [Parameter(Mandatory=$false)]
        [hashtable]$Parameters
    )
    
    $command = $null
    $reader = $null
    
    try {
        Write-Host "Executing SQLite query:" -ForegroundColor Cyan
        Write-Host $Query -ForegroundColor Gray
        
        $command = $Connection.CreateCommand()
        $command.CommandText = $Query
        
        if ($Parameters) {
            foreach ($param in $Parameters.GetEnumerator()) {
                $command.Parameters.AddWithValue($param.Key, $param.Value) | Out-Null
            }
        }
        
        Write-Host "Executing query..." -ForegroundColor Cyan
        $reader = $command.ExecuteReader()
        $results = New-Object System.Collections.ArrayList
        
        Write-Host "Processing results..." -ForegroundColor Cyan
        $rowCount = 0
        
        try {
            while ($reader.Read()) {
                $row = @{}
                for ($i = 0; $i -lt $reader.FieldCount; $i++) {
                    $row[$reader.GetName($i)] = $reader.GetValue($i)
                }
                $results.Add([PSCustomObject]$row) | Out-Null
                $rowCount++
                
                Write-Host "Found game: $($row['name'])" -ForegroundColor Green
                Write-Host "  Path: $($row['installationPath'])" -ForegroundColor Gray
            }
        }
        catch {
            Write-Host "Error reading results: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host "Stack trace: $($_.Exception.StackTrace)" -ForegroundColor Red
            throw
        }
        
        Write-Host "Query completed. Found $rowCount results." -ForegroundColor Cyan
        return $results
    }
    catch {
        Write-Host "Error executing query: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "Stack trace: $($_.Exception.StackTrace)" -ForegroundColor Red
        throw
    }
    finally {
        if ($reader) { 
            $reader.Dispose()
            Write-Host "Reader disposed." -ForegroundColor Gray
        }
        if ($command) { 
            $command.Dispose()
            Write-Host "Command disposed." -ForegroundColor Gray
        }
    }
}

function Get-InstallationPath {
    param (
        [Parameter(Mandatory=$true)]
        [object]$Row,
        
        [Parameter(Mandatory=$false)]
        [string]$PathColumn
    )
    
    # First try direct access if we have a path column
    if ($PathColumn -and $Row.$PathColumn) {
        return $Row.$PathColumn
    }
    
    # Try known columns that might contain JSON data
    foreach ($column in $Row.PSObject.Properties.Name) {
        $value = $Row.$column
        if (-not $value -or $value -isnot [string]) { continue }
        
        # Try to parse as JSON if it looks like it
        if ($value.StartsWith('{') -or $value.StartsWith('[')) {
            try {
                $json = $value | ConvertFrom-Json -ErrorAction Stop
                
                # Check for common JSON path properties
                $possibleProps = @('path', 'installPath', 'installationPath', 'gameLocation', 'folder', 'directory')
                foreach ($prop in $possibleProps) {
                    if ($json.$prop) {
                        return $json.$prop
                    }
                }
                
                # Try to find any property that might be a path
                foreach ($prop in $json.PSObject.Properties.Name) {
                    $propValue = $json.$prop
                    if ($propValue -is [string] -and 
                        ($propValue -like "*:\*" -or $propValue -like "\\*") -and
                        (Test-Path $propValue)) {
                        return $propValue
                    }
                }
            } catch {
                # Not valid JSON, continue to next check
            }
        }
        
        # Check if it's a direct file path (Windows format)
        if ($value -match '^[A-Z]:\\' -and (Test-Path $value)) {
            return $value
        }
    }
    
    return $null
}

