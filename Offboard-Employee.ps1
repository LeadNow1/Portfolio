<#

This script offboards an employee in Active Directory and Microsoft 365 Admin Center following this order: 
1) Identify employee by retrieving Entra ID and AD user account
2) Reset password in AD
3) Disable AD account and block Microsoft 365 sign-in
4) Revoke exising sign-in sessions
5) Convert mailbox to a Shared Mailbox
6) Remove user from Microsoft 365 groups
7) Remove user from Active Directory groups
8) Remove user from Exchange distribution lists
9) Remove Microsoft 365 licenses from the user

Run this script as Administrator in Powershell on the Windows Server computer with Active Directory Users And Computers installed
cd C:\IT-Automation
Set-ExecutionPolicy -ExecutionPolicy Bypass -Force
.\Offboard-Employee.ps1

#>

$ErrorActionPreference = 'Stop'
$CurrentStep = 'initialization'

try {

$CurrentStep = 'loading the Active Directory module'
Import-Module ActiveDirectory

# The ADSync module is installed with Microsoft Entra Connect Sync on the sync server.
# It's not a standalone PowerShell Gallery module, so the full product must be installed before a sync
$CurrentStep = 'checking for Microsoft Entra Connect Sync'
if (-not (Get-Module -ListAvailable -Name ADSync)) {
    throw "Microsoft Entra Connect Sync (ADSync module) is not installed on this server. Install and configure Microsoft Entra Connect Sync on this server, then rerun the offboarding script."
}
Import-Module ADSync

# Ask for employee email address information
$UserEmail = Read-Host "Enter employee email address"
if ([string]::IsNullOrWhiteSpace($UserEmail)) {
    throw "Employee email address cannot be empty."
}

$CurrentStep = 'looking up the employee in Microsoft Entra ID'
$User = Get-MgUser -UserId $UserEmail `
    -Property Id,DisplayName,UserPrincipalName,AccountEnabled,OnPremisesSyncEnabled

if (-not $User) {
    throw "User not found in Microsoft Entra ID."
}

Write-Host "Employee found: $($User.DisplayName)" -ForegroundColor Green
Write-Host "Email: $($User.UserPrincipalName)"
Write-Host "Synchronized from AD: $($User.OnPremisesSyncEnabled)"

# Reset the employee's password
# If the account is cloud-only, this AD password-reset section must be replaced with a Microsoft Graph password-profile update
$CurrentStep = 'looking up the employee in Active Directory'
$ADUser = Get-ADUser -Filter "UserPrincipalName -eq '$UserEmail'" `
    -Properties UserPrincipalName,MemberOf,Enabled

if (-not $ADUser) {
    throw "Matching Active Directory user not found."
}

$NewPassword = Read-Host "Enter temporary password" -AsSecureString

$CurrentStep = 'resetting the Active Directory password'
Set-ADAccountPassword `
    -Identity $ADUser `
    -NewPassword $NewPassword `
    -Reset

Set-ADUser -Identity $ADUser -ChangePasswordAtLogon $true

Write-Host "Password reset completed." -ForegroundColor Green

# Block Microsoft 365 sign-in to disable the user's Entra ID account
$CurrentStep = 'blocking Microsoft 365 sign-in'
Update-MgUser -UserId $UserEmail `
    -AccountEnabled:$false

Write-Host "Microsoft 365 sign-in blocked." -ForegroundColor Green

# Verify the Microsoft 365 sign-in block
# Output should show False for AccountEnabled
$CurrentStep = 'verifying Microsoft 365 sign-in is blocked'
Get-MgUser -UserId $UserEmail `
    -Property DisplayName,AccountEnabled |
    Select-Object DisplayName,AccountEnabled

# Revoke existing Microsoft 365 tokens and sessions to sign the user out of all devices and applications
$CurrentStep = 'revoking Microsoft 365 sign-in sessions'
Revoke-MgUserSignInSession -UserId $UserEmail
Write-Host "Existing sign-in sessions revoked." -ForegroundColor Green

# Disable the on-premises Active Directory user account
# This prevents the employee from authenticating against your on-premises Active Directory
$CurrentStep = 'disabling the Active Directory account'
Disable-ADAccount -Identity $ADUser
Write-Host "Active Directory account disabled." -ForegroundColor Green

# Convert the mailbox to a Shared Mailbox
# Connect to Exchange Online
$CurrentStep = 'connecting to Exchange Online'
Connect-ExchangeOnline
$CurrentStep = 'checking and converting the Exchange mailbox'
$Mailbox = Get-Mailbox -Identity $UserEmail -ErrorAction Stop

if ($Mailbox.RecipientTypeDetails -eq "UserMailbox") {

    Set-Mailbox -Identity $UserEmail -Type Shared

    Write-Host "Mailbox converted to Shared Mailbox." -ForegroundColor Green

}
elseif ($Mailbox.RecipientTypeDetails -eq "SharedMailbox") {

    Write-Host "Mailbox is already shared." -ForegroundColor Yellow

}
else {

    throw "Unexpected mailbox type. Stopping offboarding."

}

# Verify the conversion to a Shared Mailbox
# Always convert to a shared mailbox before removing M365 license
# Never delete the employee's Entra ID or AD account. The account is needed to anchor the shared mailbox.
$CurrentStep = 'verifying the mailbox conversion'
Get-Mailbox -Identity $UserEmail |
    Select-Object DisplayName,PrimarySmtpAddress,RecipientTypeDetails

# Remove Microsoft 365 group memberships, but skips groups synchronized from Active Directory for now
# Retrieve the employee's group memberships from Entra ID.
$CurrentStep = 'removing eligible Microsoft 365 group memberships'
$Groups = Get-MgUserMemberOf -UserId $User.Id -All

foreach ($GroupObject in $Groups) {

    if ($GroupObject.AdditionalProperties.'@odata.type' -eq '#microsoft.graph.group') {

        $Group = Get-MgGroup -GroupId $GroupObject.Id `
            -Property DisplayName,GroupTypes,MembershipRule,OnPremisesSyncEnabled,IsAssignableToRole

        if ($Group.OnPremisesSyncEnabled -eq $true) {
            Write-Host "Skipping AD-synchronized group: $($Group.DisplayName)" -ForegroundColor Yellow
            continue
        }

        if ($Group.MembershipRule) {
            Write-Host "Skipping dynamic group: $($Group.DisplayName)" -ForegroundColor Yellow
            continue
        }

        if ($Group.IsAssignableToRole -eq $true) {
            Write-Host "Skipping role-assignable group: $($Group.DisplayName)" -ForegroundColor Yellow
            continue
        }

        Remove-MgGroupMemberByRef `
            -GroupId $Group.Id `
            -DirectoryObjectId $User.Id

        Write-Host "Removed from: $($Group.DisplayName)" -ForegroundColor Green
    }
}

# Remove Active Directory group memberships except Domain Users group
$CurrentStep = 'removing eligible Active Directory group memberships'
$ADUser = Get-ADUser -Identity $ADUser.SamAccountName -Properties MemberOf

$ADGroups = $ADUser.MemberOf

foreach ($GroupDN in $ADGroups) {

    $Group = Get-ADGroup -Identity $GroupDN

    if ($Group.Name -ne "Domain Users") {

        Remove-ADGroupMember `
            -Identity $Group `
            -Members $ADUser `
            -Confirm:$false

        Write-Host "Removed from AD group: $($Group.Name)" -ForegroundColor Green

    }
}

# Last step: remove Microsoft 365 license
# Confirm the user's mailbox is a shared mailbox
$CurrentStep = 'checking the mailbox before license removal'
$Mailbox = Get-Mailbox -Identity $UserEmail

$MailboxStats = Get-MailboxStatistics -Identity $UserEmail

$Mailbox | Format-List RecipientTypeDetails,ArchiveStatus,LitigationHoldEnabled,InPlaceHolds

$MailboxStats | Format-List TotalItemSize

# Retrieve the employee's assigned M365 licenses:
$CurrentStep = 'retrieving Microsoft 365 license assignments'
$Licenses = Get-MgUserLicenseDetail -UserId $User.Id
$Licenses | Select-Object SkuPartNumber,SkuId

 # Remove all assigned M365 licenses
 $SkuIDs = @($Licenses | ForEach-Object { $_.SkuId })

if ($SkuIDs.Count -gt 0) {

    $CurrentStep = 'removing Microsoft 365 licenses'
    Set-MgUserLicense `
        -UserId $User.Id `
        -AddLicenses @() `
        -RemoveLicenses $SkuIDs

    Write-Host "Microsoft 365 licenses removed." -ForegroundColor Green

}
else {

    Write-Host "No licenses assigned." -ForegroundColor Yellow

}

# Remove user from Exchange distribution list groups
$CurrentStep = 'removing Exchange distribution-list memberships'
$DistributionGroups = Get-DistributionGroup -ResultSize Unlimited

foreach ($DL in $DistributionGroups) {

    $Members = Get-DistributionGroupMember `
        -Identity $DL.Identity -ResultSize Unlimited

    $IsMember = $Members | Where-Object {
        $_.PrimarySmtpAddress -eq $UserEmail
    }

    if ($IsMember) {

        Remove-DistributionGroupMember `
            -Identity $DL.Identity `
            -Member $UserEmail `
            -BypassSecurityGroupManagerCheck `
            -Confirm:$false

        Write-Host "Removed from distribution list: $($DL.DisplayName)" -ForegroundColor Green
    }
}

# Force an AD Connect Delta Sync with Entra ID
$CurrentStep = 'starting the Azure AD Connect delta sync'
Start-ADSyncSyncCycle -PolicyType delta
$CurrentStep = 'retrieving device registration status'
dsregcmd /status
if ($LASTEXITCODE -ne 0) {
    throw "dsregcmd /status exited with code $LASTEXITCODE."
}

}
catch {
    $FailureMessage = "Offboarding failed while $CurrentStep. $($_.Exception.Message) No later steps were run; review completed actions and resolve this error before retrying."
    [Console]::Error.WriteLine($FailureMessage)
    throw $FailureMessage
}
