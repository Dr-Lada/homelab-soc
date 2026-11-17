<#
.SYNOPSIS
    Creates Active Directory users from a CSV file and adds them to a group.

.DESCRIPTION
    CSV columns: GivenName, Surname, Group (Group may be empty).
    Users that already exist are skipped, so the script is safe to run twice.
    The initial password is typed once at a prompt. It is never stored in this
    file, in the CSV, or in the console history. Use ASCII letters in names.

.EXAMPLE
    .\New-LabUsers.ps1 -CsvPath .\users.csv -WhatIf   # show what would happen
    .\New-LabUsers.ps1 -CsvPath .\users.csv           # create the users
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$CsvPath,
    [string]$OuPath    = "OU=Users,OU=Lab,DC=lab,DC=internal",
    [string]$UpnSuffix = "lab.internal"
)

Import-Module ActiveDirectory
$password = Read-Host -AsSecureString "Initial password for new users"

foreach ($row in Import-Csv -Path $CsvPath) {
    $name = "$($row.GivenName) $($row.Surname)"
    $sam  = ("{0}.{1}" -f $row.GivenName, $row.Surname).ToLower()

    if (Get-ADUser -Filter "SamAccountName -eq '$sam'") {
        Write-Host "SKIP    $sam already exists"
        continue
    }

    if ($PSCmdlet.ShouldProcess($sam, "Create user in $OuPath")) {
        New-ADUser -Name $name -GivenName $row.GivenName -Surname $row.Surname `
            -SamAccountName $sam -UserPrincipalName "$sam@$UpnSuffix" `
            -Path $OuPath -AccountPassword $password -Enabled $true `
            -ChangePasswordAtLogon $true

        if ($row.Group) {
            Add-ADGroupMember -Identity $row.Group -Members $sam
        }
        Write-Host "CREATE  $sam"
    }
}
