// Topic: a pipeline that executes scripts on Windows and Linux (README §8).
// The same report runs on both kinds of machine at the same time: Bash on
// the Linux agent, PowerShell (and a classic batch command) on the Windows
// agent. Each stage checks the code out on its own agent.
pipeline {
    agent none   // no default machine: each stage picks its own

    parameters {
        string(name: 'THRESHOLD', defaultValue: '90', description: 'Fail when the disk is fuller than this (%)')
    }

    options {
        timestamps()
        timeout(time: 10, unit: 'MINUTES')
    }

    stages {
        stage('Reports') {
            parallel {
                stage('Linux') {
                    agent { label 'linux' }
                    steps {
                        sh 'bash 22-jenkins-cicd/scripts/system-report.sh'
                    }
                }
                stage('Windows') {
                    agent { label 'windows' }
                    steps {
                        // bat = cmd.exe, the classic Windows shell
                        bat 'ver && whoami'
                        // powershell = Windows PowerShell 5.1, built into Windows
                        // $env:THRESHOLD is empty on the job's first build
                        // (parameters don't exist yet, README §6.3): fall back to 90.
                        powershell '''
                            $t = if ($env:THRESHOLD) { [int]$env:THRESHOLD } else { 90 }
                            & .\\22-jenkins-cicd\\scripts\\system-report.ps1 -Threshold $t
                        '''
                    }
                }
            }
        }
    }
}
