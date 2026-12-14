// RollDeploy — Phase 2 Jenkins declarative pipeline.
// Jenkins-Driven CI/CD with Rolling Deployment on AWS (ap-southeast-2).

pipeline {

    agent any

    options {
        // One deployment pipeline run at a time; a second trigger waits in queue.
        disableConcurrentBuilds()
        skipDefaultCheckout(true)
        timestamps()
        buildDiscarder(logRotator(numToKeepStr: '20'))
        // Allow two drains and a reverse rollout on a late failure.
        timeout(time: 120, unit: 'MINUTES')
    }

    parameters {
        booleanParam(
            name: 'FORCE_DEPLOYMENT_FAILURE',
            defaultValue: false,
            description: 'Rehearse rollback: injects FORCE_UNHEALTHY=true only into the NEW container during remote deployment. Existing/rollback containers always run healthy.'
        )
    }

    environment {
        // Explicit AWS settings for every CLI call in pipeline and scripts.
        AWS_REGION         = 'ap-southeast-2'
        AWS_DEFAULT_REGION = 'ap-southeast-2'
        AWS_PAGER          = ''

        // Existing AWS infrastructure (no credentials; instance IAM roles are used).
        AWS_ACCOUNT_ID = '523614425800'
        ECR_REPO       = 'rolldeploy-app'
        ECR_REGISTRY   = "${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
        ECR_URI        = "${ECR_REGISTRY}/${ECR_REPO}"

        TG_NAME      = 'rolldeploy-tg'
        ALB_NAME     = 'rolldeploy-alb'
        APP_SERVER_1 = 'i-0a698f630ce3139dd'
        APP_SERVER_2 = 'i-0149340162642eb33'
        JENKINS_SERVER = 'i-0b354aad283b914f7'

        APP_PORT     = '8080'
        SMOKE_PORT   = '18080'
        CONTAINER_NAME = 'rolldeploy'
    }

    stages {

        stage('Checkout') {
            steps {
                checkout scm
                script {
                    // Defensive normalization: guarantee LF endings for Linux execution
                    // even if the repository was ever touched by a Windows editor.
                    sh '''sed -i 's/\\r$//' Jenkinsfile VERSION scripts/*.sh'''
                }
            }
        }

        stage('Prepare release metadata') {
            steps {
                script {
                    env.APP_VERSION = readFile('VERSION').trim()
                    env.GIT_COMMIT = sh(
                        script: 'git rev-parse --short=8 HEAD',
                        returnStdout: true
                    ).trim()
                    def stamp = sh(
                        script: 'date -u +%Y%m%d%H%M%S',
                        returnStdout: true
                    ).trim()
                    // Unique tag for the immutable ECR repository: version-build-commit-timestamp.
                    env.IMAGE_TAG = "${env.APP_VERSION}-b${env.BUILD_NUMBER}-${env.GIT_COMMIT}-${stamp}"
                    env.IMAGE = "${env.ECR_URI}:${env.IMAGE_TAG}"
                    env.RD_CHECKPOINT = "${pwd(tmp: true)}/rolldeploy-${env.BUILD_NUMBER}.json"
                    env.DEPLOY_FORCE_FAILURE = params.FORCE_DEPLOYMENT_FAILURE ? 'true' : 'false'
                }
                echo """
                |--------------------------------------------------
                | RollDeploy release metadata
                |   APP_VERSION : ${env.APP_VERSION}
                |   BUILD_NUMBER: ${env.BUILD_NUMBER}
                |   GIT_COMMIT  : ${env.GIT_COMMIT}
                |   IMAGE_TAG   : ${env.IMAGE_TAG}
                |   IMAGE       : ${env.IMAGE}
                |   FORCED FAIL : ${env.DEPLOY_FORCE_FAILURE}
                |--------------------------------------------------
                """.stripMargin()
            }
        }

        stage('Run pytest suite') {
            steps {
                // Isolated Python 3.12 environment: a throwaway container.
                sh '''
                    set -e
                    docker run --rm \
                        -v "$PWD":/workspace \
                        -w /workspace \
                        -e PYTHONDONTWRITEBYTECODE=1 \
                        python:3.12-slim \
                        bash -lc 'pip install --no-cache-dir --quiet -r requirements-dev.txt && python -m pytest -v'
                '''
            }
        }

        stage('Build Docker image') {
            steps {
                sh 'docker build -t rolldeploy:"${IMAGE_TAG}" .'
            }
        }

        stage('Smoke test container') {
            steps {
                // Temporary container on a port that is neither the Jenkins UI port
                // (8080) nor the application port used by deployments.
                sh '''
                    set -e
                    docker rm -f rolldeploy-smoke >/dev/null 2>&1 || true
                    trap 'docker rm -f rolldeploy-smoke >/dev/null 2>&1 || true' EXIT
                    docker run -d --name rolldeploy-smoke \
                        -p ${SMOKE_PORT}:8080 \
                        -e APP_VERSION=${APP_VERSION} \
                        -e BUILD_NUMBER=${BUILD_NUMBER} \
                        -e GIT_COMMIT=${GIT_COMMIT} \
                        rolldeploy:${IMAGE_TAG} >/dev/null
                    ok=0
                    for i in $(seq 1 30); do
                        if curl -sf --max-time 3 http://127.0.0.1:${SMOKE_PORT}/health >/dev/null 2>&1; then ok=1; break; fi
                        sleep 2
                    done
                    if [ "$ok" -ne 1 ]; then
                        docker logs rolldeploy-smoke || true
                        echo "FATAL: smoke container never became healthy" >&2
                        exit 1
                    fi
                    curl -fsS --max-time 5 "http://127.0.0.1:${SMOKE_PORT}/health" | grep -F '"status":"healthy"'
                    curl -fsS --max-time 5 "http://127.0.0.1:${SMOKE_PORT}/version" | python3 -c '
import json, os, sys
v = json.load(sys.stdin)
sys.exit(0 if all(v[k] == os.environ[e] for k, e in
    [("version", "APP_VERSION"), ("build_number", "BUILD_NUMBER"), ("git_commit", "GIT_COMMIT")]) else 1)'
                '''
            }
        }

        stage('Authenticate with Amazon ECR') {
            steps {
                // Instance IAM role of the Jenkins EC2 server provides the credentials.
                sh '''#!/usr/bin/env bash
                    set -Eeuo pipefail
                    aws ecr get-login-password --region "$AWS_REGION" \
                        | docker login --username AWS --password-stdin "$ECR_REGISTRY"
                '''
            }
        }

        stage('Push image to ECR') {
            steps {
                sh '''
                    set -e
                    docker tag rolldeploy:"$IMAGE_TAG" "$IMAGE"
                    docker push "$IMAGE"
                '''
            }
        }

        stage('Discover ALB target group') {
            steps {
                script {
                    def tgArn = sh(
                        script: "aws elbv2 describe-target-groups --names ${TG_NAME} --query 'TargetGroups[0].TargetGroupArn' --output text",
                        returnStdout: true
                    ).trim()
                    if (!tgArn || tgArn == 'None') {
                        error "Could not resolve target group ARN for ${TG_NAME}"
                    }
                    env.TG_ARN = tgArn
                }
                echo "Target group ARN: ${env.TG_ARN}"
            }
        }

        stage('Execute deployment') {
            steps {
                // rolling-deploy.sh decides between initial and rolling deployment,
                // performs the SSM remote work and automatic rollback on failure.
                sh '''
                    set -e
                    bash scripts/rolling-deploy.sh deploy
                '''
            }
        }

        stage('Verify ALB target health') {
            steps {
                sh '''
                    set -e
                    bash scripts/rolling-deploy.sh verify
                '''
            }
        }

        stage('Deployment summary') {
            steps {
                echo """
                |==================================================
                | RollDeploy deployment completed
                |   Version      : ${env.APP_VERSION}
                |   Jenkins build: ${env.BUILD_NUMBER}
                |   Git commit   : ${env.GIT_COMMIT}
                |   Image        : ${env.IMAGE}
                |   Target group : ${env.TG_ARN}
                |   Servers      : ${env.APP_SERVER_1}, ${env.APP_SERVER_2}
                |   Forced failure rehearsal: ${env.DEPLOY_FORCE_FAILURE}
                |==================================================
                """.stripMargin()
            }
        }
    }

    post {
        always {
            sh 'docker rmi rolldeploy:"${IMAGE_TAG}" "${IMAGE}" >/dev/null 2>&1 || true'
        }
        failure {
            echo 'Pipeline FAILED. Check the first failing stage. Deployment and verification logs include instance IDs, SSM outcomes and any rollback results.'
        }
        success {
            echo 'Pipeline SUCCESS: both ALB targets verified healthy on the new release.'
        }
    }
}
