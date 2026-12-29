# eks-terraform

Português · [English](README.md)

Uma plataforma Amazon EKS privada em Terraform, entregue ao Argo CD.

O Terraform constrói a rede, o cluster e a infraestrutura do lado da AWS, e para numa
fronteira deliberada: dois `AppProject`s do Argo CD e uma `Application` raiz. Tudo
acima disso vem do
[`platform-gitops`](https://github.com/gulinux86/platform-gitops) — Gateway API,
cert-manager, Istio em modo ambient, Karpenter, External Secrets e todas as
aplicações.

As decisões de design e seus trade-offs estão no **`ARCHITECTURE.md`** (em inglês).
Leia a seção relevante antes de mudar um padrão ligado à segurança. Atualizar a versão
do Kubernetes de um cluster tem o próprio runbook, **`UPGRADING.md`** (em inglês).

```
bootstrap/   bucket de state (KMS) + roles OIDC + SLR do Spot   roda uma vez por conta
             + roles do ECR para os pipelines das aplicações
foundation/  VPC · EKS · KMS · nós de sistema · bastion       ─┐
             VPC endpoints · add-ons base · IAM do Karpenter   │ terraform_remote_state
workload/    ALB controller · ALB de ingress · storage        ←┘
             role Pod Identity do External Secrets
             Argo CD + a entrega
                      └──▶ platform-gitops
```

- **Nada fica exposto à internet.** O compute é privado, o ALB de ingress é `internal`,
  o bastion não tem IP público — só SSM Session Manager.
- **A borda de ingress pertence ao Terraform**, não a um controller reagindo a um
  manifesto. É isso que torna o teardown ordenado (§3, §11).
- **Capacidade sob demanda.** Um node group fixo hospeda os controllers; o Karpenter
  provisiona o resto e o consolida quando ocioso.
- **Duas roles IAM, separadas em leitura/escrita.** Um plan de pull request não
  consegue alterar a AWS.

## Camadas

| Camada | É dona de | State |
|---|---|---|
| `bootstrap` | Bucket de state, roles OIDC (plan/deploy do Terraform, push/read do ECR), service-linked role do EC2 Spot | local, não commitado |
| `foundation` | VPC, EKS, KMS, node group de sistema, bastion, endpoints, add-ons base, pré-requisitos AWS do Karpenter | `foundation/<env>/terraform.tfstate` |
| `workload` | ALB controller, ALB de ingress, StorageClass, identidade do External Secrets, Argo CD, a entrega | `workload/<env>/terraform.tfstate` |

Tudo acima da entrega vem do `platform-gitops`: Gateway API, cert-manager, Istio
ambient, Karpenter, External Secrets, a stack de métricas (Prometheus, Grafana, Kiali)
e as aplicações admitidas no `tenants/` dele. Admitir uma aplicação não exige nada
deste repositório.

O `workload` lê outputs do `foundation`, então **o `foundation` é aplicado primeiro**.
O `foundation/outputs.tf` é esse contrato — o `scripts/check-layer-contract.sh` o
protege na CI. A versão do Kubernetes e as versões fixadas dos add-ons ficam em
`environments/<env>/terraform.tfvars`; **atualize-as juntas**.

## Uso

Terraform `~> 1.10`. Cada camada usa um backend parcial de
`environments/<env>/backend.hcl`.

```bash
terraform -chdir=bootstrap init && terraform -chdir=bootstrap apply -var environment=hml   # uma vez por conta

terraform -chdir=foundation init  -backend-config=environments/hml/backend.hcl
terraform -chdir=foundation apply -var-file=environments/hml/terraform.tfvars

terraform -chdir=workload   init  -backend-config=environments/hml/backend.hcl
terraform -chdir=workload   apply -var-file=environments/hml/terraform.tfvars
```

Checks sem credenciais, os mesmos que a CI roda:

```bash
terraform fmt -check -recursive
terraform -chdir=foundation init -backend=false && terraform -chdir=foundation validate
terraform -chdir=workload   init -backend=false && terraform -chdir=workload   validate
./scripts/check-layer-contract.sh
trivy config --severity HIGH,CRITICAL --ignorefile .trivyignore .

terraform -chdir=foundation/modules/network init -backend=false   # providers simulados,
terraform -chdir=foundation/modules/network test                  # sem AWS, sem infra
```

**Para destruir: use o `terraform-destroy.yml`, não um `terraform destroy` local.**
Controllers criam recursos AWS que o Terraform nunca registra, e eles prendem subnets
depois que o cluster some. O workflow congela o Argo CD, drena o Karpenter enquanto o
controller dele está vivo, termina o que sobrar, confere a VPC e então destrói em três
passadas, com uma varredura entre cada uma. Um destroy local não faz nada disso — veja
§11.

**Acesso ao cluster.** O endpoint da API do `hml` é público e restrito por CIDR:

```bash
aws eks update-kubeconfig --region us-east-1 --name eks-hml-cluster
```

Ou pelo bastion, que já tem `kubectl` — e é também de onde o ALB interno de ingress
responde (os endereços dele são privados à VPC):

```bash
aws ssm start-session --target "$(terraform -chdir=foundation output -raw bastion_instance_id)"
```

```bash
# localmente: o nome do ALB
aws elbv2 describe-load-balancers --names eks-hml-platform-ingress \
  --query 'LoadBalancers[0].DNSName' --output text
# no bastion
curl -s http://<esse nome>/sim/
```

Nada da plataforma fica exposto; acesse as UIs por port-forward:

```bash
kubectl -n argocd        port-forward svc/argocd-server 8080:80               # :8080  admin
kubectl -n observability port-forward svc/kube-prometheus-stack-grafana 3000:80   # :3000  admin
kubectl -n observability port-forward svc/kiali 20001:20001                   # :20001 sem login
kubectl -n backstage     port-forward svc/backstage 7007:7007                 # :7007  login GitHub
```

O Argo CD serve HTTP simples dentro do cluster (`argocd_server_insecure`), por isso a
porta 80.

A senha do Argo CD está em `argocd-initial-admin-secret` (criada na instalação, nova a
cada cluster). A do Grafana está em `grafana-admin`, gerada uma vez no cluster pelo
platform-gitops (`components/observability/credentials`) — estável durante a vida do
cluster, não regenerada a cada render:

```bash
kubectl -n argocd        get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
kubectl -n observability get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
```

O Kiali é somente leitura e sem autenticação, porque o único jeito de chegar nele é um
port-forward de uma máquina que já tem credenciais do cluster.

**O Kiali precisa de tráfego antes de mostrar qualquer coisa.** O grafo vem de
`istio_requests_total`, que só acumula enquanto há requisições — um cluster quieto
mostra uma topologia vazia que parece problema no mesh.

**Atualizando um cluster.** Nunca só com o `terraform-deploy`, e nunca por fora do
Terraform — o procedimento completo, os passos da execução e o que fazer quando um
deles para estão no [`UPGRADING.md`](UPGRADING.md); os motivos, na §13. Em resumo:

1. `eks-upgrade-pr` com a próxima minor — abre um pull request mudando a versão e as
   seis versões de add-ons nos dois ambientes. Faça o merge quando os checks passarem.
2. `eks-upgrade` para o `hml`, com `strict` desligado na primeira vez. Leia o resumo
   da execução: o check do caminho do tráfego e, depois, requisições e falhas por fase
   pelo ALB de ingress.
3. `eks-upgrade` para o `prod`, passando pelo revisor do Environment dele.

Apague o `upgrade/eks-<minor>` depois do merge se ele ainda existir — o
`eks-upgrade-pr` se recusa a sobrescrever um branch existente.

## CI/CD

| Workflow | Gatilho | O que faz |
|---|---|---|
| `terraform-plan` | PR, dispatch | primeiro `validate` (sem credenciais), depois `plan` por camada; comenta no PR |
| `terraform-test` | PR, dispatch | `terraform test` em todo módulo com diretório `tests/` — simulado, sem credenciais |
| `security-scan` | PR, dispatch | scan de IaC com Trivy; falha em HIGH/CRITICAL |
| `terraform-docs` | PR, dispatch | falha quando um README entre os marcadores `BEGIN_TF_DOCS` está desatualizado |
| `lint` | PR, dispatch | actionlint nos workflows (expressões, contextos e shellcheck em todo bloco `run:`) e shellcheck em todo `*.sh` versionado |
| `terraform-deploy` | dispatch (env + camada) | condicionado a testes, validate e Trivy; depois, por camada, plan → aprovação na página da execução → apply desse mesmo plan (§9) |
| `terraform-destroy` | dispatch (env + camada + confirmação digitada) | teardown ordenado (§11) |
| `eks-upgrade-pr` | dispatch (minor de destino) | sobe a versão do Kubernetes e as seis versões de add-ons em hml e prod, confere se Karpenter, Istio, cert-manager e Argo CD a suportam; envia um branch e abre o PR (§13) |
| `eks-upgrade` | dispatch (env) | atualiza um cluster vivo: preflight, compatibilidade dos componentes, redundância do caminho do tráfego, depois control plane, nós de sistema, add-ons e — segurados até o fim — os nós do Karpenter, com um gate de saúde após cada fase e uma probe pelo ALB de ingress reportando requisições com falha por fase (§13) |

Arquivos com prefixo `_` são reutilizáveis (`on: workflow_call`) e não são disparados
diretamente. Os gates do deploy chamam os mesmos workflows que os checks de pull
request, então um gate não consegue divergir do check que espelha. A autenticação AWS
vem de uma composite action no
[`ci-templates`](https://github.com/gulinux86/ci-templates), fixada por SHA de commit.

**Adicionar uma suíte de testes não exige editar workflow** — a lista de módulos vem
dos diretórios que contêm `tests/`.

Seis dos doze módulos têm suítes: `network`, `cluster`, `eks-addons`, `karpenter`,
`managed-node-group`, `platform-ingress` — 16 blocos run, 55 asserções, todos com
providers simulados. Eles afirmam invariantes de segurança, não contagens de recursos:
que as subnets públicas não têm a tag `role/elb`, que o load balancer de ingress é
`internal`, que o Karpenter só consegue terminar o que leva as duas tags dele, que os
nós de sistema seguem a versão do cluster, que o CoreDNS fica espalhado entre nós. O
`bastion` é a lacuna que importa (§12).

Deploys nunca são automáticos no merge. A `master` é a única origem de deploy; plans de
pull request sempre resolvem para `hml`.

A `master` é protegida: toda mudança passa por pull request, e `lint`,
`terraform-test`, `scan / trivy` e `check` (terraform-docs) precisam estar verdes para
o merge. Não há revisão obrigatória, porque existe um único mantenedor (§12).

Duas roles: a de plan é somente leitura e confiada para `:pull_request`; a de deploy
escreve e é confiada **só** para `:environment:<env>`. O GitHub só carimba essa claim
num job que declara um Environment, e a política de branch do Environment (só
`master`) é o que impede um branch de emiti-la para si. Veja §9.

Segredos por conta: `<ENV>_PLAN_ROLE_ARN`, `<ENV>_DEPLOY_ROLE_ARN`.

O `bootstrap` também guarda as roles que os pipelines de aplicação usam (`ecr.tf`):
`github-actions-ecr-push` para o `service-release` do ci-templates (só a partir da
`main`, só `apps/*`) e `github-actions-ecr-read` para a CI do app-gitops. Os ARNs vão
em cada repositório de aplicação (`ECR_PUSH_ROLE_ARN`) e no app-gitops
(`ECR_READ_ROLE_ARN`).

## Estrutura

```
bootstrap/     bucket de state + roles OIDC + roles do ECR + service-linked role do Spot
foundation/    main.tf outputs.tf variables.tf backend.tf provider.tf
               environments/{hml,prod}/{terraform.tfvars,backend.hcl}
               modules/{network,cluster,managed-node-group,bastion,
                        vpc-endpoints,eks-addons,karpenter}/
workload/      mesmo formato
               modules/{aws-load-balancer-controller,platform-ingress,
                        storage,external-secrets-identity,argocd,
                        argocd-bootstrap}/
scripts/       check-layer-contract.sh · eks-upgrade.sh
.github/       plan · test · security-scan · docs · lint · deploy · destroy ·
               eks-upgrade-pr · eks-upgrade
.trivyignore   exceções aceitas — cada uma precisa de um motivo escrito
UPGRADING.md   o runbook de upgrade do EKS
```

Os `README.md` dos módulos são saída do terraform-docs sob um título escrito à mão;
regenere com `terraform-docs -c .terraform-docs.yml <dir>` em vez de editar à mão — a
CI falha o pull request caso contrário. Adicionar uma suíte de testes não exige editar
workflow (veja CI/CD).
