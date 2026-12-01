// Topic: a pipeline from Git that builds the three-tier app and deploys it
// to "production" - namespace weather on the k3s cluster (README §7).
//
// Checkout (Jenkins does it: "Pipeline script from SCM") → build both images
// with Podman → import them into k3s → deploy everything with the
// namespace-only deployer account → wait for migrations and rollouts →
// smoke-test the public URL.
pipeline {
    agent { label 'linux' }

    environment {
        APP_URL = 'https://weather.143.14.22.130.nip.io'   // change the IP to yours
        // <build number>-<first 7 chars of the commit>, e.g. 12-ab12cd3:
        // every build gets a new, traceable image tag.
        TAG = "${env.BUILD_NUMBER}-${env.GIT_COMMIT.take(7)}"
        // On a k3s node, `kubectl` is the k3s binary itself, and it tries to
        // read k3s's root-only /etc/rancher/k3s/config.yaml ("permission
        // denied" warnings). Point it at a file that doesn't exist.
        K3S_CONFIG_FILE = '/nonexistent'
    }

    options {
        timestamps()
        timeout(time: 20, unit: 'MINUTES')
        disableConcurrentBuilds()          // two deploys at once would fight
    }

    stages {
        stage('Build images') {
            // Podman builds as the jenkins user, without a Docker daemon.
            steps {
                sh '''
                    podman build -t localhost/three-tier-backend:$TAG backend/
                    podman build -t localhost/three-tier-frontend:$TAG --build-arg BUILD_ID=$TAG frontend/
                '''
            }
        }

        stage('Import into k3s') {
            // No registry: save the images as archives into the drop folder,
            // and let the one root-owned script jenkins may run with sudo
            // import them into k3s's containerd.
            steps {
                sh '''
                    podman save -o /var/lib/jenkins/k3s-images/backend-$TAG.tar localhost/three-tier-backend:$TAG
                    podman save -o /var/lib/jenkins/k3s-images/frontend-$TAG.tar localhost/three-tier-frontend:$TAG
                    sudo /usr/local/sbin/k3s-import-images
                '''
            }
        }

        stage('Deploy') {
            steps {
                withCredentials([
                    file(credentialsId: 'k3s-deployer-kubeconfig', variable: 'KUBECONFIG'),
                    string(credentialsId: 'weather-db-password', variable: 'DB_PASSWORD')
                ]) {
                    sh '''
                        # The two objects that don't come from k8s/app/: the
                        # password (from a Jenkins credential) and the SQL
                        # migrations (from database/migrations/ in this commit).
                        # "create --dry-run | apply" = create or update.
                        kubectl create secret generic postgres-secret \
                          --from-literal=POSTGRES_PASSWORD="$DB_PASSWORD" --dry-run=client -o yaml | kubectl apply -f -
                        kubectl create configmap db-migrations \
                          --from-file=database/migrations --dry-run=client -o yaml | kubectl apply -f -

                        # A Job's pod template can't be changed, so the
                        # migration Job is deleted and created fresh each time.
                        kubectl delete job db-migrate --ignore-not-found

                        # Everything else: render, put in this build's tag, apply.
                        kubectl kustomize 22-jenkins-cicd/k8s/app \
                          | sed "s/PIPELINE_TAG/$TAG/g" \
                          | kubectl apply -f -
                    '''
                }
            }
        }

        stage('Wait for rollout') {
            steps {
                withCredentials([file(credentialsId: 'k3s-deployer-kubeconfig', variable: 'KUBECONFIG')]) {
                    sh '''
                        kubectl rollout status statefulset/postgres --timeout=180s
                        kubectl wait --for=condition=complete job/db-migrate --timeout=180s
                        kubectl rollout status deployment/backend --timeout=180s
                        kubectl rollout status deployment/frontend --timeout=180s
                    '''
                }
            }
        }

        stage('Smoke test') {
            // The public URL, through Traefik and HTTPS, like a user.
            steps {
                sh '''
                    for i in $(seq 1 30); do
                      v=$(curl -fsS "$APP_URL/health" | sed -n 's/.*"version":"\\([^"]*\\)".*/\\1/p') || true
                      [ "$v" = "$TAG" ] && break
                      sleep 2
                    done
                    echo "health reports version: $v"
                    [ "$v" = "$TAG" ]                                   # the NEW backend answers
                    curl -fsS "$APP_URL/" | grep -q '<title>Weather Board'  # frontend serves the page
                    CITY="jenkins-$TAG"                                  # unique per build
                    curl -fsS "$APP_URL/api/v1/forecast?latitude=23.81&longitude=90.41&city=$CITY" \
                      | grep -q '"current"'                              # backend -> Open-Meteo
                    curl -fsS "$APP_URL/api/v1/history" | grep -q "$CITY" # Postgres write + read
                    echo "smoke test passed"
                '''
            }
        }
    }

    post {
        success {
            echo "Deployed ${env.TAG} to ${env.APP_URL}"
        }
        failure {
            // Show why, using the same restricted account.
            withCredentials([file(credentialsId: 'k3s-deployer-kubeconfig', variable: 'KUBECONFIG')]) {
                sh 'kubectl get pods -o wide; kubectl get events --sort-by=.lastTimestamp | tail -20 || true'
            }
        }
        always {
            // Images are in k3s now; don't fill the jenkins user's disk.
            sh 'podman image prune -af >/dev/null || true'
        }
    }
}
