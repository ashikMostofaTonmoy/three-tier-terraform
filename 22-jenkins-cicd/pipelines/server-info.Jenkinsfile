// Topic: a basic pipeline that collects information from production servers
// (README §6). Logs in over SSH as the low-privilege user "monitor" with the
// key stored in Jenkins (credential "prod-server-ssh"), runs read-only
// commands, and keeps the report as a build artifact.
pipeline {
    agent { label 'linux' }

    parameters {
        // One or more servers, separated by spaces. Each must accept the
        // "monitor" user's key and be in the jenkins user's known_hosts.
        string(name: 'SERVERS', defaultValue: '143.14.22.130', description: 'Production servers (space-separated)')
    }

    options {
        timestamps()                       // a time on every log line
        timeout(time: 5, unit: 'MINUTES')  // never hang forever on a dead server
    }

    stages {
        stage('Collect') {
            steps {
                // sshagent loads the private key into an ssh-agent for the
                // commands inside it only; the key never touches the disk.
                sshagent(credentials: ['prod-server-ssh']) {
                    sh '''
                        rm -f report.txt
                        for host in $SERVERS; do
                          echo "===== $host =====" | tee -a report.txt
                          ssh -o BatchMode=yes monitor@"$host" '
                            echo "hostname : $(hostname)"
                            echo "os       : $(. /etc/os-release && echo "$PRETTY_NAME")"
                            echo "kernel   : $(uname -r)"
                            echo "uptime   : $(uptime -p)"
                            echo "load     : $(cut -d" " -f1-3 /proc/loadavg)"
                            echo "memory   : $(free -h | awk "/^Mem/ {print \\$3\\" used of \\"\\$2}")"
                            echo "disk /   : $(df -h / | awk "NR==2 {print \\$5\\" used of \\"\\$2}")"
                            echo "k3s      : $(systemctl is-active k3s)"
                            echo "failed   : $(systemctl --failed --no-legend | wc -l) failed systemd units"
                          ' | tee -a report.txt
                        done
                    '''
                }
            }
        }
        stage('Check') {
            steps {
                // Turn the report into a pass/fail signal: fail the build if
                // any server has a nearly full disk.
                sh '''
                    # No report = nothing was checked: that's a failure, not a pass.
                    # (Happens on a job's very first build: Jenkins only learns
                    # the parameters by running the Jenkinsfile once - README §6.3.)
                    if [ ! -s report.txt ]; then echo "Empty report: no server was checked"; exit 1; fi
                    if grep -E "disk /   : (9[0-9]|100)% used" report.txt; then
                      echo "A disk is over 90 % full"; exit 1
                    fi
                    echo "All disks below 90 %"
                '''
            }
        }
    }

    post {
        always {
            archiveArtifacts artifacts: 'report.txt', allowEmptyArchive: true
        }
    }
}
