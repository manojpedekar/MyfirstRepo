# Windows_Powershell
Windows admin regular scripts
This is will be more organized repo as we have done testing before.

#shorter the pwd path in the terminal
function prompt { "$(Split-Path -Leaf (Get-Location))> " }
Set-ExecutionPolicy -ExecutionPolicy Unrestricted -Scope Process -Confirm:$false -Force


Updating foreman api as below.
$token = Read-Host -Prompt 'Paste new Foreman PAT' -AsSecureString
$plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
[Runtime.InteropServices.Marshal]::SecureStringToBSTR($token))
$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("bzaveri:$plain"))
[Environment]::SetEnvironmentVariable('FOREMAN_AUTH', $b64, 'User')
Write-Host "FOREMAN_AUTH updated (length $($b64.Length))"



