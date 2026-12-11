#!/usr/bin/env bash
# Uma rodada de tentativa de criar a VM Always Free popularmed-teste em Vinhedo (GitHub Actions).
# Sai 0 quando nao ha vaga ou a API falhou de passagem (a proxima execucao tenta de novo); sai 1 em erro permanente.
set -uo pipefail

REGIAO="sa-vinhedo-1"
NOME="popularmed-teste"
FORMA="VM.Standard.A1.Flex"
DISCO_GB=100
VCN="vcn-popularmed"
SUBNET_NOME="subnet-publica"
TAMANHOS=("2 12" "1 6")
PAUSA_ENTRE_TAMANHOS=30
ERRO_REPETIVEL='out of host capacity|"status": 429|TooManyRequests'
ERRO_PASSAGEIRO='"status": (429|5[0-9][0-9])|TooManyRequests|timed out|Connection'
ERRO_COTA='LimitExceeded|QuotaExceeded|quotas were exceeded'
COMPARTIMENTO="${OCI_TENANCY_OCID:?}"
CHAVE_SSH="${SSH_PUBLIC_KEY:?}"
TOPICO_ID="${OCI_TOPIC_OCID:?}"
ERROS=$(mktemp)

main() {
  local existente
  existente=$(instancia_a1_existente) || adiar "falha ao listar instancias"
  mascarar "$existente"
  [[ -n "$existente" ]] && { log "ja existe instancia A1: $existente"; concluir "$existente"; return 0; }
  descobrir_recursos
  local primeiro=1
  for tamanho in "${TAMANHOS[@]}"; do
    read -r ocpus memoria <<<"$tamanho"
    if [[ $primeiro -eq 0 ]]; then
      sleep "$PAUSA_ENTRE_TAMANHOS"
      existente=$(instancia_a1_existente) || adiar "falha ao listar instancias"
      mascarar "$existente"
      [[ -n "$existente" ]] && { log "outra execucao criou a VM: $existente"; concluir "$existente"; return 0; }
    fi
    primeiro=0
    log "tentando $ocpus OCPU / $memoria GB"
    local criada status
    criada=$(tentar_criar "$ocpus" "$memoria")
    status=$?
    mascarar "$criada"
    [[ $status -eq 2 ]] && exit 1
    [[ $status -eq 0 ]] && { concluir "$criada"; return 0; }
  done
  log "sem vaga nesta execucao"
}

oci_() { oci --region "$REGIAO" "$@"; }

log() { echo "[$(date -u '+%d/%m %H:%M:%S') UTC] $*" >&2; }

# Repositorio publico: o Actions troca o valor por *** em todo log posterior. So no shell principal,
# porque dentro de $(...) a linha ::add-mask:: seria capturada em vez de chegar ao runner.
mascarar() { [[ -n "${1:-}" ]] && echo "::add-mask::$1"; return 0; }

# Segunda camada para texto vindo da Oracle: some com qualquer OCID ou IPv4 que o add-mask nao conheca.
limpar() { sed -E 's/ocid1\.[^"[:space:],]+/ocid1.***/g; s/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/***/g'; }

# Erro passageiro (429, 5xx, rede) adia para a proxima execucao; qualquer outro (ex.: 401) falha o job.
adiar() {
  if grep -Eqi "$ERRO_PASSAGEIRO" "$ERROS"; then
    log "$1 (erro passageiro); a proxima execucao tenta de novo"
    exit 0
  fi
  log "$1:"
  limpar <"$ERROS" >&2
  exit 1
}

# Falha da chamada vira status != 0, nunca "lista vazia": por isso o oci roda fora do pipe com o jq.
# Qualquer A1 viva conta, nao so pelo nome: o script do Cloud Shell pode estar rodando em paralelo.
instancia_a1_existente() {
  local lista
  lista=$(oci_ compute instance list -c "$COMPARTIMENTO" --all 2>"$ERROS") || return 1
  [[ -z "$lista" ]] && return 0
  jq -r --arg f "$FORMA" '[.data[] | select(.shape == $f and ."lifecycle-state" != "TERMINATED" and ."lifecycle-state" != "TERMINATING")][0].id // empty' <<<"$lista"
}

descobrir_recursos() {
  local vcn_id imagens
  AD=$(oci_ iam availability-domain list -c "$COMPARTIMENTO" --query 'data[0].name' --raw-output 2>"$ERROS") || adiar "falha ao listar ADs"
  mascarar "$AD"
  vcn_id=$(oci_ network vcn list -c "$COMPARTIMENTO" --display-name "$VCN" --query 'data[0].id' --raw-output 2>"$ERROS") || adiar "falha ao listar VCNs"
  mascarar "$vcn_id"
  [[ -z "$vcn_id" ]] && { log "VCN $VCN nao encontrada"; exit 1; }
  SUBNET=$(oci_ network subnet list -c "$COMPARTIMENTO" --vcn-id "$vcn_id" --display-name "$SUBNET_NOME" --query 'data[0].id' --raw-output 2>"$ERROS") || adiar "falha ao listar sub-redes"
  mascarar "$SUBNET"
  imagens=$(oci_ compute image list -c "$COMPARTIMENTO" --operating-system "Canonical Ubuntu" --operating-system-version "24.04" --shape "$FORMA" --sort-by TIMECREATED --sort-order DESC --all 2>"$ERROS") || adiar "falha ao listar imagens"
  IMAGEM=$(jq -r '[.data[] | select(."display-name" | test("Minimal") | not)][0].id // empty' <<<"$imagens")
  mascarar "$IMAGEM"
  if [[ -z "$AD" || -z "$SUBNET" || -z "$IMAGEM" ]]; then
    log "recurso nao encontrado: AD='$AD' SUBNET='$SUBNET' IMAGEM='$IMAGEM'"
    exit 1
  fi
}

# Imprime o OCID da VM criada; status 1 quando nao ha vaga, 2 em erro permanente.
tentar_criar() {
  local ocpus=$1 memoria=$2 metadados saida
  metadados=$(jq -nc --arg k "$CHAVE_SSH" '{ssh_authorized_keys: $k}')
  if saida=$(oci_ compute instance launch --no-retry -c "$COMPARTIMENTO" --availability-domain "$AD" --display-name "$NOME" --shape "$FORMA" --shape-config "{\"ocpus\": $ocpus, \"memoryInGBs\": $memoria}" --image-id "$IMAGEM" --boot-volume-size-in-gbs "$DISCO_GB" --subnet-id "$SUBNET" --assign-public-ip true --metadata "$metadados" 2>"$ERROS"); then
    local id
    id=$(jq -r '.data.id // empty' <<<"$saida")
    [[ -z "$id" ]] && { log "launch sem id na resposta: $(limpar <<<"$saida")"; return 2; }
    echo "$id"
    return 0
  fi
  if grep -Eqi "$ERRO_REPETIVEL" "$ERROS"; then
    log "  recusado: $(grep -oiE '"message": "[^"]{0,90}' "$ERROS" | head -1 | limpar)"
    return 1
  fi
  if grep -Eqi "$ERRO_COTA" "$ERROS"; then
    log "COTA OU LIMITE EXCEDIDO: nao e falta de vaga, confira a politica so-always-free e os volumes existentes"
  else
    log "erro inesperado:"
  fi
  limpar <"$ERROS" >&2
  return 2
}

concluir() {
  local id=$1 dados ocpus memoria ip mensagem
  mascarar "$id"
  echo "criada=true" >>"${GITHUB_OUTPUT:-/dev/null}"
  oci_ compute instance get --instance-id "$id" --wait-for-state RUNNING --max-wait-seconds 900 >/dev/null 2>"$ERROS" || { log "aviso: a VM nao chegou a RUNNING no tempo esperado"; limpar <"$ERROS" >&2; }
  dados=$(oci_ compute instance get --instance-id "$id" 2>"$ERROS") || { limpar <"$ERROS" >&2; dados='{}'; }
  ocpus=$(jq -r '.data."shape-config".ocpus // "?"' <<<"$dados")
  memoria=$(jq -r '.data."shape-config"."memory-in-gbs" // "?"' <<<"$dados")
  ip=$(oci_ compute instance list-vnics --instance-id "$id" --query 'data[0]."public-ip"' --raw-output 2>"$ERROS") || { limpar <"$ERROS" >&2; ip="?"; }
  [[ "$ip" != "?" ]] && mascarar "$ip"
  mensagem="VM $NOME ($id) em $REGIAO: $FORMA, $ocpus OCPU / $memoria GB, IP publico $ip"
  log "$mensagem"
  if oci_ ons message publish --topic-id "$TOPICO_ID" --title "VM $NOME criada" --body "$mensagem" >/dev/null 2>"$ERROS"; then
    echo "VM $NOME criada; dados no e-mail do topico." >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
  else
    log "FALHA AO PUBLICAR O AVISO no topico; veja a VM no console da Oracle"
    limpar <"$ERROS" >&2
    echo "**VM $NOME criada, mas o aviso por e-mail falhou: veja IP e forma no console da Oracle.**" >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
  fi
}

main
