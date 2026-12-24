Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Autounattend'
Import-Tiny11Module -Name 'Tiny11.PostBoot'

Describe "Embedded autounattend template drift" {
    # Compare line-ending-insensitive: .gitattributes enforces *.psm1 = CRLF and *.xml = LF (default),
    # so the embedded here-string and the file will always have different EOL bytes. The drift we
    # actually care about is content drift (placeholders, structure), not EOL bytes.
    It "embedded constant equals autounattend.template.xml (content-equal modulo EOL + trailing newline)" {
        $filePath = "$PSScriptRoot/../autounattend.template.xml"
        $file     = (Get-Content $filePath -Raw -Encoding UTF8) -replace "`r`n", "`n"
        $file     = $file.TrimEnd("`n")
        $embedded = (Get-Tiny11EmbeddedAutounattend) -replace "`r`n", "`n"
        $embedded = $embedded.TrimEnd("`n")
        $embedded | Should -Be $file
    }
}

Describe "First sign-in launcher (PB-1)" {
    # Windows does not run SetupComplete.cmd on a PC with an OEM product key, so both answer files
    # start it at the first sign-in instead. Standard uses the template, Core its own small file.
    BeforeAll {
        $script:sources = @{
            Standard = [xml](Get-Content "$PSScriptRoot/../autounattend.template.xml" -Raw -Encoding UTF8)
            Core     = [xml](New-Tiny11FirstLogonUnattendXml)
        }
        $script:ns = New-Object System.Xml.XmlNamespaceManager (New-Object System.Xml.NameTable)
        $script:ns.AddNamespace('u', 'urn:schemas-microsoft-com:unattend')
        $script:launcher = Get-Tiny11FirstLogonCommandLine
    }

    It "the <_> answer file runs the launcher once per architecture, in the oobeSystem pass" -ForEach @('Standard', 'Core') {
        $doc = $script:sources[$_]
        $commands = @($doc.SelectNodes('//u:FirstLogonCommands/u:SynchronousCommand', $script:ns))
        $commands.Count | Should -Be 2
        foreach ($command in $commands) {
            $command.SelectSingleNode('u:CommandLine', $script:ns).InnerText | Should -Be $script:launcher
            $command.SelectSingleNode('u:Order', $script:ns).InnerText       | Should -Be '1'
            $command.GetAttribute('action', 'http://schemas.microsoft.com/WMIConfig/2002/State') | Should -Be 'add'
        }
        $components = @($doc.SelectNodes('/u:unattend/u:settings[@pass="oobeSystem"]/u:component[u:FirstLogonCommands]', $script:ns))
        @($components | ForEach-Object { $_.name } | Sort-Object -Unique) | Should -Be 'Microsoft-Windows-Shell-Setup'
        @($components | ForEach-Object { $_.processorArchitecture } | Sort-Object) | Should -Be @('amd64', 'arm64')
    }

    It "the Core answer file changes nothing else in Setup or OOBE" {
        $doc = $script:sources['Core']
        @($doc.DocumentElement.SelectNodes('*')).Count                      | Should -Be 1   # one settings pass
        @($doc.SelectNodes('//u:component/*', $script:ns) | ForEach-Object { $_.LocalName } | Sort-Object -Unique) | Should -Be 'FirstLogonCommands'
    }

    It "the launcher starts SetupComplete.cmd only while it exists and is ours" {
        # Ours deletes itself when it has run, so there is nothing to start twice. A script the
        # source image brought is not ours to run a second time.
        $script:launcher | Should -Match 'findstr /l /c:"\[tiny11options\]" "%SystemRoot%\\Setup\\Scripts\\SetupComplete\.cmd" >nul 2>&1 && call '
        $script:launcher.Length | Should -BeLessOrEqual 1024   # the documented limit for CommandLine
        New-Tiny11PostBootSetupCompleteScript | Should -Match '\[tiny11options\]'
    }
}
