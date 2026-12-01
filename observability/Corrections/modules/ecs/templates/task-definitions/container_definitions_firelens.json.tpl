%{~ if false ~}
Commentaire (non rendu) — template firelens : conteneur applicatif + log-router (fluent-bit) + grafana-alloy.

Variables template_vars requises (une variable absente fait échouer le plan : « vars map does not contain key ») :
  app_name                                : string  — nom du conteneur applicatif ; doit être égal à load_balancers.container_name
  app_image                               : string
  alloy_image                             : string
  port_mappings                           : list(object({ port, protocol? }))
  mount_points                            : list(object({ source_volume, container_path, read_only? }))
                                            NON VIDE : le sidecar alloy lit mount_points[0].source_volume.
                                            Chaque source_volume doit exister dans task_definition.volumes (sinon erreur ECS à l'apply).
  observability.alloy_log_group           : string
  log_configuration.options.awslogs_region: string

Variable optionnelle (rendue par le module, jamais lue directement par ce template ; alloy_loki_config est fournie par le module) :
  alloy_custom_stages                     : string — blocs "stage.*" insérés dans loki.process "filter_logs" (config alloy), après
                                            stage.structured_metadata. Exemple :
                                              stage.drop {
                                                expression = "healthz"
                                              }
                                            Un bloc invalide fait échouer le démarrage d'alloy : le sidecar n'est pas essentiel,
                                            la tâche tourne alors sans collecte de logs. À tester avant de déployer.
%{~ endif ~}
[
  {
    "name": "${app_name}",
    "image": "${app_image}",
    "essential": true,
    "stopTimeout": 30,
    "dependsOn": [
      { "containerName": "log-router",    "condition": "START" },
      { "containerName": "grafana-alloy", "condition": "HEALTHY" }
    ],
    "environment": [
      { "name": "OTEL_EXPORTER_OTLP_ENDPOINT", "value": "http://127.0.0.1:4318" },
      { "name": "OTEL_EXPORTER_OTLP_PROTOCOL", "value": "http/protobuf" }
    ],
    "portMappings": ${jsonencode([
      for pm in port_mappings : {
        containerPort = pm.port
        hostPort      = pm.port
        protocol      = try(pm.protocol, "tcp")
      }
    ])},
    "mountPoints": ${jsonencode([
      for mp in mount_points : {
        sourceVolume  = mp.source_volume
        containerPath = mp.container_path
        readOnly      = try(mp.read_only, false)
      }
    ])},
    "dependsOn": [
      {
        "containerName": "log-router",
        "condition": "START"
      },
      {
        "containerName": "grafana-alloy",
        "condition": "START"
      }
    ],
    "logConfiguration": {
      "logDriver": "awsfirelens",
      "options": {
        "Name": "loki",
        "host": "127.0.0.1",
        "port": "3100",
        "labels": "job=ecs-app,container=${app_name},source=stdout",
        "remove_keys": "container_id,ecs_task_arn",
        "label_keys": "$container_name,$ecs_cluster"
      }
    }
  },
  {
    "name": "log-router",
    "image": "public.ecr.aws/aws-observability/aws-for-fluent-bit:stable",
    "essential": false,
    "stopTimeout": 30,
    "dependsOn": [
      { "containerName": "grafana-alloy", "condition": "HEALTHY" }
    ],
    "user": "0",
    "firelensConfiguration": {
      "type": "fluentbit",
      "options": {
        "enable-ecs-log-metadata": "true"
      }
    },
    "logConfiguration": {
      "logDriver": "awslogs",
      "options": {
        "awslogs-group": "${observability.alloy_log_group}",
        "awslogs-region": "${log_configuration.options.awslogs_region}",
        "awslogs-stream-prefix": "firelens"
      }
    }
  },
  {
    "name": "grafana-alloy",
    "image": "${alloy_image}",
    "essential": false,
    "stopTimeout": 30,
    "healthCheck": {
      "command": ["CMD-SHELL", "bash -c 'exec 3<>/dev/tcp/127.0.0.1/4318' || exit 1"],
      "interval": 10,
      "timeout": 5,
      "retries": 3,
      "startPeriod": 20
    },    
    "entryPoint": ["/bin/sh", "-c"],
    "command": [
      "printf '%s' \"$ALLOY_CONFIG\" > /tmp/config.alloy && exec alloy run /tmp/config.alloy --storage.path=/tmp/alloy-store"
    ],
    "mountPoints": [
      {
        "sourceVolume": "${mount_points[0].source_volume}",
        "containerPath": "/mnt/app-logs",
        "readOnly": true
      }
    ],
    "environment": [
      {
        "name": "ALLOY_CONFIG",
        "value": ${jsonencode(alloy_loki_config)}
      }
    ],
    "logConfiguration": {
      "logDriver": "awslogs",
      "options": {
        "awslogs-group": "${observability.alloy_log_group}",
        "awslogs-region": "${log_configuration.options.awslogs_region}",
        "awslogs-stream-prefix": "alloy"
      }
    }
  }
]
