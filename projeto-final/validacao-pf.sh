#!/usr/bin/env bash
################################################################################
# VALIDAÇÃO DO PROJETO FINAL — LSOR (BSI 2026.2)
# Serviços de rede com login unificado, nas VMs do LabRedes (fase B)
#
# Roda no gw do grupo e confere, pela rede interna:
#   - o próprio gw: nomes, placas, encaminhamento, NAT, portas encaminhadas,
#     firewall, persistência das regras e login pelo LDAP;
#   - cada servidor (ns1, ns2, www, bd, samba, ldap), por SSH com o
#     administrador: nome, rede, rota pelo gw, DNS, internet, SSSD, sudo e o
#     serviço da VM;
#   - os serviços vistos de fora da VM, como quem testa de outra VM: DNS (direto, reverso,
#     serial, views), LDAP, login com a conta de um integrante em todas as
#     VMs, Samba, web com /admin e SFTP restrito do novato.
#
# Uso (no gw):
#   1. Edite a seção "CONFIGURAÇÃO DO GRUPO" (número do grupo e logins).
#   2. Execute:
#        sudo bash validacao-pf.sh
#   3. O script pede as senhas (não aparecem na tela nem no relatório) e grava
#      o relatório em validacao-pf-grupoX-AAAAMMDD-HHMM.txt, na pasta atual.
#   4. Copie o relatório para a pasta validacao/ do repositório do grupo.
#
# O script não altera configuração nenhuma. Ele só grava e apaga um arquivo de
# teste no compartilhamento do grupo (Samba) e na pasta do novato (SFTP).
# Se faltar algum programa de teste no gw (dig, sshpass, curl, smbclient,
# ldapsearch), ele instala com o apt.
################################################################################

# ============================ CONFIGURAÇÃO DO GRUPO ===========================
GRUPO=0                                   # número do grupo (0 = modelo)
TURMA="bsi-26-2"
MEMBROS=( "fulano.tal" "beltrano.silva" "cicrano.souza" )   # logins do LDAP
NOVATO="novato"
ADMIN="administrador"
WAN_IF="ens160"                           # rede externa 10.26.2.0/24
LAN_IF="ens192"                           # rede interna do grupo (/28)
EXT_BASE=""                               # vazio = calculado pelo grupo
# ==============================================================================

# Senhas: pedidas na execução. Para rodar sem perguntas, exporte antes
# ADMIN_SENHA, MEMBRO_SENHA e NOVATO_SENHA (use sudo -E).

if [[ $EUID -ne 0 ]]; then
  echo "Execute com sudo: sudo bash $0"
  exit 1
fi

# ------------------------------ Valores esperados -----------------------------
DOMINIO="grupo${GRUPO}.${TURMA}.maceio.lab"
BASEDN="dc=grupo${GRUPO},dc=${TURMA},dc=maceio,dc=lab"
GRUPO_LDAP="lsor-g${GRUPO}"
SHARE="grupo${GRUPO}"
MASK=28
BASE=$((16 * GRUPO))
REDE="192.168.26.${BASE}"
if [[ -z "$EXT_BASE" ]]; then
  if [[ $GRUPO -eq 0 ]]; then EXT_BASE=51; else EXT_BASE=$((101 + 7 * (GRUPO - 1))); fi
fi

SERVICOS=( gw ns1 ns2 www bd samba ldap )        # VM1 a VM7
declare -A IP EXT
for k in "${!SERVICOS[@]}"; do
  s=${SERVICOS[$k]}
  IP[$s]="192.168.26.$((BASE + k + 1))"
  EXT[$s]="10.26.2.$((EXT_BASE + k))"
done
GWIP=${IP[gw]}; GWEXT=${EXT[gw]}
NS1IP=${IP[ns1]}; NS2IP=${IP[ns2]}; WWWIP=${IP[www]}
BDIP=${IP[bd]}; SAMBAIP=${IP[samba]}; LDAPIP=${IP[ldap]}

# --------------------------------- Saída --------------------------------------
if [[ -t 1 ]]; then
  RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
else
  RED=''; GREEN=''; YELLOW=''; BLUE=''; NC=''
fi

PASSED=0; FAILED=0; WARNINGS=0
SECAO=""
declare -A S_OK S_FALHA S_AVISO
ORDEM_SECOES=()

secao(){
  SECAO="$1"; ORDEM_SECOES+=( "$1" )
  S_OK[$1]=0; S_FALHA[$1]=0; S_AVISO[$1]=0
  echo ""; echo -e "${BLUE}→ $1${NC}"
}
ok(){    echo -e "${GREEN}[PASSOU]${NC} $1"; PASSED=$((PASSED + 1)); S_OK[$SECAO]=$(( ${S_OK[$SECAO]} + 1 )); }
falha(){ echo -e "${RED}[FALHOU]${NC} $1"; FAILED=$((FAILED + 1)); S_FALHA[$SECAO]=$(( ${S_FALHA[$SECAO]} + 1 )); }
aviso(){ echo -e "${YELLOW}[AVISO]${NC}  $1"; WARNINGS=$((WARNINGS + 1)); S_AVISO[$SECAO]=$(( ${S_AVISO[$SECAO]} + 1 )); }
info(){  echo -e "${BLUE}[INFO]${NC}   $1"; }

# Lê as linhas "OK|...", "FALHA|...", "AVISO|..." e "INFO|..." produzidas
# pelas verificações remotas e conta cada uma.
contabiliza(){
  local prefixo=$1 linha tipo msg n=0
  while IFS= read -r linha; do
    tipo=${linha%%|*}; msg=${linha#*|}
    case "$tipo" in
      OK)    ok "[$prefixo] $msg";    n=$((n + 1)) ;;
      FALHA) falha "[$prefixo] $msg"; n=$((n + 1)) ;;
      AVISO) aviso "[$prefixo] $msg"; n=$((n + 1)) ;;
      INFO)  info "[$prefixo] $msg";  n=$((n + 1)) ;;
    esac
  done
  return $(( n == 0 ))
}

# ---------------------------- Dependências ------------------------------------
faltando=()
command -v dig        >/dev/null || faltando+=( dnsutils )
command -v sshpass    >/dev/null || faltando+=( sshpass )
command -v curl       >/dev/null || faltando+=( curl )
command -v smbclient  >/dev/null || faltando+=( smbclient )
command -v ldapsearch >/dev/null || faltando+=( ldap-utils )
if (( ${#faltando[@]} )); then
  echo "Instalando no gw os programas de teste: ${faltando[*]}"
  DEBIAN_FRONTEND=noninteractive apt-get -qq update >/dev/null 2>&1
  DEBIAN_FRONTEND=noninteractive apt-get -qq -y install "${faltando[@]}" >/dev/null 2>&1 \
    || echo "Não foi possível instalar ${faltando[*]}: os testes que dependem deles serão marcados como falha."
fi

# ------------------------------- Senhas ---------------------------------------
MEMBRO=${MEMBROS[0]}
if [[ -z "${ADMIN_SENHA+x}" ]]; then
  read -rsp "Senha do $ADMIN nos servidores (Enter = usar chave SSH): " ADMIN_SENHA; echo
fi
if [[ -z "${MEMBRO_SENHA+x}" ]]; then
  read -rp  "Integrante para o teste de login [$MEMBRO]: " r; [[ -n "$r" ]] && MEMBRO=$r
  read -rsp "Senha do LDAP de $MEMBRO: " MEMBRO_SENHA; echo
fi
if [[ -z "${NOVATO_SENHA+x}" ]]; then
  read -rsp "Senha do $NOVATO (Enter = pular os testes do novato): " NOVATO_SENHA; echo
fi

TMPD=$(mktemp -d); chmod 700 "$TMPD"
trap 'rm -rf "$TMPD"' EXIT

ARQ="validacao-pf-grupo${GRUPO}-$(date +%Y%m%d-%H%M).txt"
exec > >(tee >(sed -u 's/\x1b\[[0-9;]*m//g' > "$ARQ")) 2>&1

# ------------------------------- SSH ------------------------------------------
SSH_OPTS=( -o ConnectTimeout=6 -o StrictHostKeyChecking=accept-new
           -o UserKnownHostsFile="$TMPD/known_hosts" -o LogLevel=ERROR )

# ssh_cmd IP USUARIO SENHA COMANDO  (senha vazia = chave SSH)
ssh_cmd(){
  local ip=$1 user=$2 pass=$3; shift 3
  if [[ -n "$pass" ]]; then
    SSHPASS="$pass" sshpass -e ssh "${SSH_OPTS[@]}" -o PubkeyAuthentication=no \
      -o PreferredAuthentications=password,keyboard-interactive \
      -o NumberOfPasswordPrompts=1 "$user@$ip" "$@"
  else
    ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$user@$ip" "$@"
  fi
}

################################################################################
# Verificações executadas como root dentro de cada VM.
# Elas só imprimem linhas OK|, FALHA|, AVISO| e INFO|.
################################################################################
_ok(){ echo "OK|$*"; }
_falha(){ echo "FALHA|$*"; }
_aviso(){ echo "AVISO|$*"; }
_info(){ echo "INFO|$*"; }

r_rede(){
  local h n def ndef dns dom r
  h=$(hostname)
  [[ "$h" == "$NOME.$DOMINIO" ]] && _ok "Hostname $h" || _falha "Hostname '$h' (esperado $NOME.$DOMINIO)"
  grep -Eq "^127\.0\.1\.1[[:space:]]+$NOME\.${DOMINIO//./\\.}" /etc/hosts \
    && _ok "/etc/hosts: 127.0.1.1 com o FQDN da VM" \
    || _aviso "/etc/hosts: linha 127.0.1.1 sem $NOME.$DOMINIO"
  ip -4 -o addr show "$LAN_IF" | grep -q " $MEUIP/$MASK " \
    && _ok "$LAN_IF com $MEUIP/$MASK" \
    || _falha "$LAN_IF sem $MEUIP/$MASK (tem: $(ip -4 -o addr show "$LAN_IF" | awk '{print $4}' | xargs))"
  ip -4 -o addr show "$WAN_IF" | grep -q " $MEUEXT/" \
    && _ok "$WAN_IF mantém $MEUEXT" || _aviso "$WAN_IF sem o IP externo $MEUEXT"
  def=$(ip -4 route show default | xargs); ndef=$(ip -4 route show default | wc -l)
  if [[ $ndef -eq 1 && "$def" == *"via $GWIP dev $LAN_IF"* ]]; then
    _ok "Rota padrão única, via gw ($GWIP)"
  else
    _falha "Rota padrão: '${def:-nenhuma}' (esperado: uma só, via $GWIP dev $LAN_IF)"
  fi
  if grep -Eqs '^[[:space:]]*dhcp4:[[:space:]]*(true|yes)' /etc/netplan/*.yaml; then
    _falha "Netplan com dhcp4: true"
  else
    _ok "Netplan sem DHCP"
  fi
  n=$(ls /etc/netplan/*.yaml 2>/dev/null | wc -l)
  [[ $n -eq 1 ]] || _aviso "$n arquivos em /etc/netplan (o esperado é um)"
  dns=$(resolvectl dns "$LAN_IF" 2>/dev/null)
  dom=$(resolvectl domain "$LAN_IF" 2>/dev/null)
  [[ "$dns" == *"$NS1IP"* && "$dns" == *"$NS2IP"* ]] \
    && _ok "DNS da VM: ns1 e ns2 do grupo" \
    || _falha "DNS da $LAN_IF não é ns1 e ns2 ($NS1IP, $NS2IP): '${dns#*:}'"
  [[ "$dom" == *"$DOMINIO"* ]] && _ok "Domínio de busca $DOMINIO" || _aviso "Domínio de busca sem $DOMINIO"
  [[ "$(resolvectl dns "$WAN_IF" 2>/dev/null)" == *[0-9].[0-9]* ]] && _aviso "$WAN_IF ainda tem servidor DNS (fase B: só o IP)"
  ping -c 2 -W 2 1.1.1.1 >/dev/null 2>&1 && _ok "Internet: ping 1.1.1.1" || _falha "Sem resposta de 1.1.1.1"
  ip route get 1.1.1.1 | grep -q "via $GWIP" \
    && _ok "Saída para a internet pelo gw" \
    || _falha "Saída para a internet não passa pelo gw: $(ip route get 1.1.1.1 | head -1 | xargs)"
  getent hosts google.com >/dev/null && _ok "Resolve nomes externos (google.com)" || _falha "Não resolve google.com"
  r=$(getent hosts "ldap.$DOMINIO" | awk '{print $1; exit}')
  [[ "$r" == "$LDAPIP" ]] && _ok "ldap.$DOMINIO -> $r (IP interno)" || _falha "ldap.$DOMINIO -> '${r:-nada}' (esperado $LDAPIP)"
}

r_login(){
  local m linha uid sh perm
  systemctl is-active --quiet sssd && _ok "SSSD ativo" || _falha "SSSD inativo"
  if [[ -f /etc/sssd/sssd.conf ]]; then
    perm=$(stat -c %a /etc/sssd/sssd.conf)
    [[ "$perm" == 600 ]] && _ok "sssd.conf com permissão 600" || _aviso "sssd.conf com permissão $perm (o SSSD exige 600)"
    grep -Eq "^[[:space:]]*ldap_uri[[:space:]]*=[[:space:]]*ldaps?://ldap(\.|/|[[:space:]]|$)" /etc/sssd/sssd.conf \
      && _ok "ldap_uri pelo nome do servidor" \
      || _aviso "ldap_uri não usa o nome ldap.$DOMINIO: $(grep -E '^[[:space:]]*ldap_uri' /etc/sssd/sssd.conf | xargs)"
  else
    _falha "/etc/sssd/sssd.conf não existe"
  fi
  for m in "${MEMBROS[@]}"; do
    linha=$(getent passwd "$m")
    if [[ -z "$linha" ]]; then _falha "getent passwd $m: não encontrado"; continue; fi
    uid=$(cut -d: -f3 <<<"$linha")
    if grep -q "^$m:" /etc/passwd; then
      _falha "$m ainda é conta local (/etc/passwd)"
    elif id -nG "$m" 2>/dev/null | tr ' ' '\n' | grep -qx "$GRUPO_LDAP"; then
      _ok "$m vem do LDAP (uid $uid) e está no $GRUPO_LDAP"
    else
      _falha "$m vem do LDAP, mas não está no grupo $GRUPO_LDAP"
    fi
  done
  linha=$(getent passwd "$NOVATO")
  if [[ -n "$linha" ]]; then
    sh=$(cut -d: -f7 <<<"$linha")
    [[ "$sh" == */nologin ]] && _ok "$NOVATO no LDAP, sem shell ($sh)" || _falha "$NOVATO com shell $sh (esperado /usr/sbin/nologin)"
  else
    _falha "getent passwd $NOVATO: não encontrado"
  fi
  grep -q pam_mkhomedir /etc/pam.d/common-session && _ok "pam_mkhomedir ativo" || _falha "pam_mkhomedir ausente (pam-auth-update --enable mkhomedir)"
  if sudo -l -U "${MEMBROS[0]}" 2>/dev/null | grep -q "(ALL"; then
    _ok "sudo liberado para ${MEMBROS[0]}"
  else
    _falha "sudo não liberado para ${MEMBROS[0]}"
  fi
  grep -rqsE "^%${GRUPO_LDAP}[[:space:]]" /etc/sudoers /etc/sudoers.d/ \
    && _ok "sudoers com a regra %$GRUPO_LDAP" || _aviso "Nenhuma regra %$GRUPO_LDAP no sudoers"
  sshd -T 2>/dev/null | grep -qi '^passwordauthentication yes' \
    && _ok "SSH aceita login por senha" || _falha "SSH com PasswordAuthentication no"
}

r_ns1(){
  systemctl is-active --quiet named && _ok "named ativo" || _falha "named inativo"
  named-checkconf -z >/dev/null 2>&1 && _ok "named-checkconf -z sem erros (configuração e zonas)" \
    || _falha "named-checkconf -z com erro: $(named-checkconf -z 2>&1 | grep -iv 'loaded serial' | head -2 | xargs)"
  local conf; conf=$(cat /etc/bind/named.conf /etc/bind/named.conf.local /etc/bind/named.conf.options 2>/dev/null)
  grep -Eq "type[[:space:]]+(primary|master)" <<<"$conf" && _ok "Zona(s) como primário" || _falha "Nenhuma zona type primary"
  grep -q "in-addr.arpa" <<<"$conf" && _ok "Zona reversa declarada" || _falha "Zona reversa não declarada"
  grep -Eq "allow-transfer[^;]*$NS2IP" <<<"$conf" && _ok "allow-transfer para o ns2 ($NS2IP)" || _falha "allow-transfer sem o ns2 ($NS2IP)"
  grep -Eq "also-notify[^;]*$NS2IP" <<<"$conf" && _ok "also-notify para o ns2" || _aviso "also-notify sem o ns2 (o NS da zona já notifica, mas o enunciado pede)"
  grep -Eq '^[[:space:]]*view[[:space:]]' <<<"$conf" && _ok "Views interna e externa configuradas" || _aviso "Sem views (fase B pede visão interna e externa)"
  ss -lnu | grep -q "$NS1IP:53" && _ok "Escutando 53/UDP em $NS1IP" || _falha "Não escuta 53/UDP em $NS1IP"
}

r_ns2(){
  systemctl is-active --quiet named && _ok "named ativo" || _falha "named inativo"
  named-checkconf >/dev/null 2>&1 && _ok "named-checkconf sem erros" || _falha "named-checkconf com erro"
  local conf; conf=$(cat /etc/bind/named.conf /etc/bind/named.conf.local 2>/dev/null)
  grep -Eq "type[[:space:]]+(secondary|slave)" <<<"$conf" && _ok "Zona(s) como secundário" || _falha "Nenhuma zona type secondary"
  if grep -Eq "(primaries|masters)[^;]*$NS1IP" <<<"$conf"; then
    _ok "Busca a zona no IP interno do ns1 ($NS1IP)"
  else
    _falha "primaries sem o IP interno do ns1 ($NS1IP): $(grep -Eo '(primaries|masters)[^;]*;' <<<"$conf" | head -1)"
  fi
  ls /var/cache/bind/ 2>/dev/null | grep -qiE "grupo|db\.|\.zone|in-addr" \
    && _ok "Arquivos de zona transferidos em /var/cache/bind" || _aviso "Nenhum arquivo de zona em /var/cache/bind"
}

r_ldap(){
  local dump m e uid b64
  systemctl is-active --quiet slapd && _ok "slapd ativo" || { _falha "slapd inativo"; return; }
  ss -lnt | grep -qE ':389[[:space:]]' && _ok "Escutando 389/TCP" || _falha "Não escuta 389/TCP"
  dump=$(slapcat -o ldif-wrap=no -b "$BASEDN" 2>/dev/null)
  [[ -n "$dump" ]] && _ok "Base $BASEDN existe" || { _falha "Base $BASEDN não encontrada"; return; }
  entrada(){ awk -v RS= -v dn="dn: $1," 'index($0, dn) == 1' <<<"$dump"; }
  grep -qi "^dn: ou=usuarios,$BASEDN" <<<"$dump" && _ok "ou=usuarios" || _falha "ou=usuarios ausente"
  grep -qi "^dn: ou=grupos,$BASEDN"   <<<"$dump" && _ok "ou=grupos"   || _falha "ou=grupos ausente"
  e=$(entrada "cn=$GRUPO_LDAP")
  if [[ -n "$e" ]]; then
    grep -q "^objectClass: posixGroup" <<<"$e" && grep -q "^gidNumber: 10000$" <<<"$e" \
      && _ok "$GRUPO_LDAP: posixGroup, gidNumber 10000" || _falha "$GRUPO_LDAP sem posixGroup ou gidNumber 10000"
  else
    _falha "Grupo $GRUPO_LDAP não existe"
  fi
  e=$(entrada "cn=sftpusers")
  if [[ -n "$e" ]]; then
    grep -q "^gidNumber: 10001$" <<<"$e" && grep -q "^memberUid: $NOVATO$" <<<"$e" \
      && _ok "sftpusers: gidNumber 10001, membro $NOVATO" || _falha "sftpusers sem gidNumber 10001 ou sem o $NOVATO"
  else
    _falha "Grupo sftpusers não existe"
  fi
  for m in "${MEMBROS[@]}" "$NOVATO"; do
    e=$(entrada "uid=$m")
    if [[ -z "$e" ]]; then _falha "Usuário $m não existe no LDAP"; continue; fi
    uid=$(awk '/^uidNumber:/{print $2}' <<<"$e")
    if [[ "$m" == "$NOVATO" ]]; then
      [[ "$uid" == 10100 ]] && _ok "$m: uidNumber 10100" || _falha "$m: uidNumber $uid (esperado 10100)"
    else
      (( uid >= 10001 )) 2>/dev/null && _ok "$m: uidNumber $uid" || _falha "$m: uidNumber '$uid' (esperado 10001 ou mais)"
      grep -q "^homeDirectory: /home/$m$" <<<"$e" || _falha "$m: homeDirectory diferente de /home/$m"
      grep -q "^loginShell: /bin/bash$" <<<"$e" || _aviso "$m: loginShell diferente de /bin/bash"
      grep -q "^memberUid: $m$" <<<"$(entrada "cn=$GRUPO_LDAP")" || _falha "$m não é memberUid do $GRUPO_LDAP"
    fi
    if grep -q "^userPassword:: " <<<"$e"; then
      b64=$(awk '/^userPassword:: /{print $2}' <<<"$e" | base64 -d 2>/dev/null)
      [[ "$b64" == "{"* ]] && _ok "$m: senha com hash ${b64%%\}*}}" || _falha "$m: senha em texto puro no LDAP"
    elif grep -q "^userPassword: " <<<"$e"; then
      _falha "$m: senha em texto puro no LDAP"
    else
      _falha "$m: sem userPassword"
    fi
  done
}

r_bd(){
  local users
  systemctl is-active --quiet mariadb && _ok "MariaDB ativo" || { _falha "MariaDB inativo"; return; }
  if ss -lnt | grep -qE "($BDIP|0\.0\.0\.0|\*):3306"; then
    _ok "Escutando 3306/TCP na rede"
  else
    _falha "MariaDB só local (bind-address): $(ss -lnt | grep 3306 | awk '{print $4}' | xargs)"
  fi
  mysql -NBe "SHOW DATABASES" 2>/dev/null | grep -qx projeto && _ok "Banco projeto existe" || _falha "Banco projeto não existe"
  [[ $(mysql -NBe "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='projeto'" 2>/dev/null) -gt 0 ]] \
    && _ok "Tabelas criadas no banco projeto" || _falha "Banco projeto sem tabelas"
  users=$(mysql -NBe "SELECT CONCAT(user,'@',host) FROM mysql.user WHERE user NOT IN ('root','mysql','mariadb.sys','debian-sys-maint','')" 2>/dev/null | xargs)
  _info "Usuários do banco: ${users:-nenhum}"
  if [[ " $users " == *"@% "* ]]; then
    _falha "Usuário da aplicação liberado para qualquer host (%)"
  elif [[ "$users" == *"@$WWWIP"* || "$users" == *"@www.$DOMINIO"* ]]; then
    _ok "Usuário da aplicação só a partir do www ($WWWIP)"
  else
    _falha "Nenhum usuário liberado para o IP interno do www ($WWWIP)"
  fi
}

r_www(){
  local vh dr site cfg perm sshdn
  systemctl is-active --quiet apache2 && _ok "Apache ativo" || { _falha "Apache inativo"; return; }
  vh=$(grep -lrsE "ServerName[[:space:]]+www\.${DOMINIO//./\\.}" /etc/apache2/sites-enabled/ | head -1)
  if [[ -n "$vh" ]]; then
    _ok "Virtual host www.$DOMINIO habilitado ($(basename "$vh"))"
    dr=$(awk '/^[[:space:]]*DocumentRoot/{print $2; exit}' "$vh" | tr -d '"')
    [[ "$dr" == */public ]] && _ok "DocumentRoot publica só a pasta public/ ($dr)" || _falha "DocumentRoot não termina em /public ($dr)"
    site=${dr%/public}
    [[ "$(stat -c %G "$site" 2>/dev/null)" == "$GRUPO_LDAP" ]] \
      && _ok "Pasta do site pertence ao $GRUPO_LDAP" || _falha "Pasta do site ($site) não pertence ao $GRUPO_LDAP"
    cfg="$site/app/config.php"
    if [[ -f "$cfg" ]]; then
      perm=$(stat -c %a "$cfg")
      [[ "${perm: -1}" == 0 ]] && _ok "config.php sem leitura para outros ($perm)" || _falha "config.php legível por todos ($perm)"
    else
      _aviso "config.php não encontrado em $site/app"
    fi
    grep -Eq "Require[[:space:]]+ldap-group[[:space:]]+cn=$GRUPO_LDAP," "$vh" \
      && _ok "/admin restrito ao grupo $GRUPO_LDAP do LDAP" || _falha "Virtual host sem 'Require ldap-group cn=$GRUPO_LDAP,...'"
  else
    _falha "Nenhum virtual host com ServerName www.$DOMINIO em sites-enabled"
  fi
  apache2ctl -M 2>/dev/null | grep -q php && _ok "Módulo PHP carregado" || _falha "Módulo PHP não carregado"
  apache2ctl -M 2>/dev/null | grep -q authnz_ldap && _ok "Módulo authnz_ldap carregado" || _falha "Módulo authnz_ldap não carregado"
  php -m 2>/dev/null | grep -qi pdo_mysql && _ok "php-mysql (pdo_mysql) instalado" || _falha "php-mysql não instalado"
  sshdn=$(sshd -T -C "user=$NOVATO,host=teste,addr=$GWIP" 2>/dev/null)
  grep -qi '^chrootdirectory /srv/sftp' <<<"$sshdn" && _ok "SSH: $NOVATO com ChrootDirectory /srv/sftp" || _falha "SSH: $NOVATO sem ChrootDirectory /srv/sftp/..."
  grep -qi '^forcecommand internal-sftp' <<<"$sshdn" && _ok "SSH: $NOVATO com ForceCommand internal-sftp" || _falha "SSH: $NOVATO sem ForceCommand internal-sftp"
  [[ "$(stat -c '%U %a' /srv/sftp/$NOVATO 2>/dev/null)" =~ ^root\ 7[0-5][0-5]$ ]] \
    && _ok "/srv/sftp/$NOVATO de root, sem escrita para outros" || _falha "/srv/sftp/$NOVATO deve ser de root com 755 ($(stat -c '%U %a' /srv/sftp/$NOVATO 2>/dev/null))"
  [[ "$(stat -c %U /srv/sftp/$NOVATO/arquivos 2>/dev/null)" == "$NOVATO" ]] \
    && _ok "/srv/sftp/$NOVATO/arquivos pertence ao $NOVATO" || _falha "/srv/sftp/$NOVATO/arquivos não pertence ao $NOVATO"
}

r_samba(){
  local secs m
  systemctl is-active --quiet smbd && _ok "smbd ativo" || { _falha "smbd inativo"; return; }
  ss -lnt | grep -qE ':445[[:space:]]' && _ok "Escutando 445/TCP" || _falha "Não escuta 445/TCP"
  secs=$(testparm -s 2>/dev/null)
  grep -q '^\[publico\]' <<<"$secs" && _ok "Compartilhamento [publico]" || _falha "Compartilhamento [publico] ausente"
  grep -q "^\[$SHARE\]" <<<"$secs" && _ok "Compartilhamento [$SHARE]" || _falha "Compartilhamento [$SHARE] ausente"
  testparm -s --section-name="$SHARE" 2>/dev/null | grep -Eq "valid users = .*$GRUPO_LDAP" \
    && _ok "[$SHARE] só para o @$GRUPO_LDAP" || _falha "[$SHARE] sem 'valid users = @$GRUPO_LDAP'"
  testparm -s --section-name=publico 2>/dev/null | grep -Eq "write list = .*$GRUPO_LDAP" \
    && _ok "[publico] com escrita para o @$GRUPO_LDAP" || _aviso "[publico] sem 'write list = @$GRUPO_LDAP'"
  [[ "$(stat -c '%a %G' /srv/arquivos/$SHARE 2>/dev/null)" == "2770 $GRUPO_LDAP" ]] \
    && _ok "/srv/arquivos/$SHARE com 2770 e grupo $GRUPO_LDAP" || _falha "/srv/arquivos/$SHARE: $(stat -c '%a %G' /srv/arquivos/$SHARE 2>/dev/null) (esperado 2770 $GRUPO_LDAP)"
  [[ "$(stat -c '%a %G' /srv/arquivos/publico 2>/dev/null)" == "2775 $GRUPO_LDAP" ]] \
    && _ok "/srv/arquivos/publico com 2775 e grupo $GRUPO_LDAP" || _aviso "/srv/arquivos/publico: $(stat -c '%a %G' /srv/arquivos/publico 2>/dev/null) (esperado 2775 $GRUPO_LDAP)"
  for m in "${MEMBROS[@]}"; do
    pdbedit -L 2>/dev/null | grep -q "^$m:" && _ok "$m cadastrado no Samba (smbpasswd)" || _falha "$m não cadastrado no Samba (smbpasswd -a)"
  done
}

# Monta o script que vai para a VM: variáveis + funções + chamadas
script_remoto(){
  local nome=$1; shift
  local NOME=$nome MEUIP=${IP[$nome]} MEUEXT=${EXT[$nome]}
  declare -p NOME MEUIP MEUEXT DOMINIO BASEDN GRUPO_LDAP SHARE MASK GWIP NS1IP NS2IP \
             WWWIP BDIP SAMBAIP LDAPIP LAN_IF WAN_IF MEMBROS NOVATO
  declare -f _ok _falha _aviso _info r_rede r_login r_ns1 r_ns2 r_ldap r_bd r_www r_samba
  echo "$*"
}

# Roda as verificações como root na VM, entrando com o administrador
roda_remoto(){
  local nome=$1; shift
  local cmd; cmd=$(script_remoto "$nome" "$@")
  if [[ -n "$ADMIN_SENHA" ]]; then
    ssh_cmd "${IP[$nome]}" "$ADMIN" "$ADMIN_SENHA" "sudo -S -p '' bash -c $(printf %q "$cmd")" <<<"$ADMIN_SENHA" 2>/dev/null
  else
    ssh_cmd "${IP[$nome]}" "$ADMIN" "" "sudo -n bash -c $(printf %q "$cmd")" </dev/null 2>/dev/null
  fi
}

porta(){ timeout 3 bash -c "</dev/tcp/$1/$2" &>/dev/null; }

################################################################################
echo "==============================================================="
echo " Validação do Projeto Final LSOR 2026.2 — Grupo $GRUPO"
echo " Domínio: $DOMINIO   Rede interna: $REDE/$MASK"
echo " gw: $GWEXT (WAN $WAN_IF) / $GWIP (LAN $LAN_IF)"
echo " Data/hora: $(TZ=America/Maceio date '+%d/%m/%Y %H:%M:%S')"
echo " Executado em: $(hostname)   Integrante testado: $MEMBRO"
echo "==============================================================="

################################################################################
# 1. Gateway
################################################################################
secao "1. Gateway: nomes, placas e encaminhamento"
h=$(hostname)
[[ "$h" == "gw.$DOMINIO" ]] && ok "Hostname $h" || falha "Hostname '$h' (esperado gw.$DOMINIO)"
ip -4 -o addr show "$WAN_IF" | grep -q " $GWEXT/" && ok "WAN $WAN_IF com $GWEXT" \
  || falha "WAN $WAN_IF sem $GWEXT (tem: $(ip -4 -o addr show "$WAN_IF" | awk '{print $4}' | xargs))"
ip -4 -o addr show "$LAN_IF" | grep -q " $GWIP/$MASK " && ok "LAN $LAN_IF com $GWIP/$MASK" \
  || falha "LAN $LAN_IF sem $GWIP/$MASK (tem: $(ip -4 -o addr show "$LAN_IF" | awk '{print $4}' | xargs))"
def=$(ip -4 route show default | xargs)
[[ $(ip -4 route show default | wc -l) -eq 1 && "$def" == *"dev $WAN_IF"* ]] \
  && ok "Rota padrão única pela WAN ($def)" || falha "Rota padrão do gw: '${def:-nenhuma}' (esperado uma só, pela $WAN_IF)"
[[ $(sysctl -n net.ipv4.ip_forward) == 1 ]] && ok "net.ipv4.ip_forward = 1" || falha "net.ipv4.ip_forward = 0"
grep -rqsE '^[[:space:]]*net\.ipv4\.ip_forward[[:space:]]*=[[:space:]]*1' /etc/sysctl.conf /etc/sysctl.d/ \
  && ok "ip_forward persistente (sysctl.conf ou sysctl.d)" || falha "ip_forward não está em /etc/sysctl.conf nem em /etc/sysctl.d"
ping -c 2 -W 2 1.1.1.1 >/dev/null 2>&1 && ok "gw alcança a internet" || falha "gw sem internet (ping 1.1.1.1)"

secao "2. Gateway: NAT, portas encaminhadas e firewall"
nat=$(iptables -t nat -S 2>/dev/null)
if grep -Eq -- "-A POSTROUTING .*-s $REDE/$MASK .*-o $WAN_IF .*-j MASQUERADE" <<<"$nat"; then
  ok "MASQUERADE de $REDE/$MASK saindo pela $WAN_IF"
  pk=$(iptables -t nat -L POSTROUTING -n -v -x | awk -v r="$REDE/$MASK" '$3=="MASQUERADE" && $8==r {print $1; exit}')
  [[ "${pk:-0}" -gt 0 ]] && ok "MASQUERADE em uso ($pk pacotes)" || aviso "MASQUERADE com contador zerado"
else
  falha "Sem MASQUERADE de $REDE/$MASK saindo pela $WAN_IF"
fi
n=$(grep -c -- "-j MASQUERADE" <<<"$nat"); [[ $n -gt 1 ]] && aviso "$n regras MASQUERADE (duplicadas?)"

dnat(){ # proto porta destino descricao
  if grep -E -- "-A PREROUTING " <<<"$nat" | grep -E -- "-p $1 " | grep -E -- "--dport $2( |$)" \
       | grep -Eq -- "--to-destination $3(:[0-9]+)?( |$)"; then
    ok "DNAT $1/$2 -> $3 ($4)"
  else
    falha "Sem DNAT $1/$2 -> $3 ($4)"
  fi
}
dnat udp 53   "$NS1IP"     "DNS no ns1"
dnat tcp 53   "$NS1IP"     "DNS no ns1"
dnat tcp 80   "$WWWIP"     "web no www"
dnat tcp 2222 "$WWWIP:22"  "SFTP no www"
dnat tcp 445  "$SAMBAIP"   "Samba"
for s in ldap bd ns2; do
  grep -q -- "--to-destination ${IP[$s]}" <<<"$nat" && falha "$s (${IP[$s]}) publicado no gw: deve ficar só na rede interna"
done
for p in 53 80 2222 445; do
  n=$(grep -E -- "-A PREROUTING " <<<"$nat" | grep -cE -- "--dport $p( |$)")
  [[ $n -gt 2 ]] && aviso "$n regras DNAT para a porta $p (duplicadas?)"
done

fwd=$(iptables -S FORWARD 2>/dev/null)
grep -q -- "-P FORWARD DROP" <<<"$fwd" && ok "Política da FORWARD = DROP" || falha "Política da FORWARD não é DROP"
grep -Eq -- "-A FORWARD .*(ESTABLISHED,RELATED|RELATED,ESTABLISHED).*-j ACCEPT" <<<"$fwd" \
  && ok "FORWARD aceita respostas (ESTABLISHED,RELATED)" || falha "FORWARD sem a regra ESTABLISHED,RELATED"
grep -Eq -- "-A FORWARD .*-i $LAN_IF .*-o $WAN_IF .*-j ACCEPT|-A FORWARD .*-s $REDE/$MASK .*-j ACCEPT" <<<"$fwd" \
  && ok "FORWARD libera a saída da rede interna" || falha "FORWARD sem a saída $LAN_IF -> $WAN_IF"
grep -Eq -- "-A FORWARD .*-i $WAN_IF .*-o $LAN_IF .*(ctstate DNAT|--dport).*-j ACCEPT|-A FORWARD .*ctstate DNAT.*-j ACCEPT" <<<"$fwd" \
  && ok "FORWARD libera as conexões encaminhadas (DNAT)" || falha "FORWARD sem liberar as conexões das portas encaminhadas"
dup=$(grep -- "-A FORWARD" <<<"$fwd" | sort | uniq -d | wc -l)
[[ $dup -gt 0 ]] && aviso "$dup regra(s) duplicada(s) na FORWARD"
zer=$(iptables -L FORWARD -n -v -x | awk 'NR>2 && $3=="ACCEPT" && $1==0' | wc -l)
[[ $zer -gt 0 ]] && aviso "$zer regra(s) ACCEPT da FORWARD com contador zerado"
if dpkg -s iptables-persistent >/dev/null 2>&1; then
  ok "iptables-persistent instalado"
  rv4=$(cat /etc/iptables/rules.v4 2>/dev/null)
  grep -q MASQUERADE <<<"$rv4" && grep -q DNAT <<<"$rv4" && grep -q ':FORWARD DROP' <<<"$rv4" \
    && ok "rules.v4 salvo com NAT, DNAT e FORWARD DROP" || falha "rules.v4 desatualizado (sudo netfilter-persistent save)"
else
  falha "iptables-persistent não instalado"
fi

secao "3. Gateway: login unificado"
contabiliza "gw" < <(NOME=gw MEUIP=$GWIP MEUEXT=$GWEXT r_login) || falha "[gw] verificações não executadas"

################################################################################
# 4. Rede interna
################################################################################
secao "4. Rede interna: alcance dos servidores"
for s in ns1 ns2 www bd samba ldap; do
  ping -c 2 -W 2 "${IP[$s]}" >/dev/null 2>&1 && ok "ping $s (${IP[$s]})" || falha "ping $s (${IP[$s]}) sem resposta"
done
for par in "ns1 53" "ns2 53" "www 80" "www 22" "bd 3306" "samba 445" "ldap 389"; do
  read -r s p <<<"$par"
  porta "${IP[$s]}" "$p" && ok "Porta $p aberta em $s" || falha "Porta $p fechada em $s (${IP[$s]})"
done

################################################################################
# 5. Servidores (por SSH, como administrador)
################################################################################
for s in ns1 ns2 www bd samba ldap; do
  secao "5.$s Servidor $s (${IP[$s]})"
  contabiliza "$s" < <(roda_remoto "$s" "r_rede; r_login; r_$s") \
    || falha "[$s] não foi possível entrar como $ADMIN e usar o sudo (senha, chave ou SSH)"
done

################################################################################
# 6. DNS visto de fora
################################################################################
secao "6. DNS: zonas, secundário, reverso e views"
for srv in ns1 ns2; do
  for s in gw ns1 ns2 www bd samba ldap; do
    r=$(dig +short +time=2 +tries=1 @"${IP[$srv]}" "$s.$DOMINIO" A | tail -1)
    [[ "$r" == "${IP[$s]}" ]] && ok "@$srv $s.$DOMINIO -> $r" || falha "@$srv $s.$DOMINIO -> '${r:-nada}' (esperado ${IP[$s]})"
  done
done
dig +time=2 +tries=1 @"$NS1IP" "www.$DOMINIO" A | grep -Eq 'flags:[^;]* aa' && ok "ns1 responde com autoridade (flag aa)" || falha "ns1 sem a flag aa"
dig +time=2 +tries=1 @"$NS2IP" "www.$DOMINIO" A | grep -Eq 'flags:[^;]* aa' && ok "ns2 responde com autoridade (flag aa)" || falha "ns2 sem a flag aa: a zona não foi transferida"
ns=$(dig +short @"$NS1IP" "$DOMINIO" NS | xargs)
[[ "$ns" == *"ns1.$DOMINIO."* && "$ns" == *"ns2.$DOMINIO."* ]] && ok "Registros NS: $ns" || falha "Registros NS sem ns1 e ns2: '$ns'"
s1=$(dig +short @"$NS1IP" "$DOMINIO" SOA | awk '{print $3}')
s2=$(dig +short @"$NS2IP" "$DOMINIO" SOA | awk '{print $3}')
[[ -n "$s1" && "$s1" == "$s2" ]] && ok "Mesmo serial no ns1 e no ns2 ($s1)" || falha "Serial diferente: ns1='$s1' ns2='$s2'"
[[ "$s1" =~ ^20[0-9]{8}$ ]] && ok "Serial no formato AAAAMMDDnn" || aviso "Serial '$s1' fora do formato AAAAMMDDnn"
for s in ldap www; do
  for srv in ns1 ns2; do
    r=$(dig +short @"${IP[$srv]}" -x "${IP[$s]}" | head -1)
    [[ "$r" == "$s.$DOMINIO." ]] && ok "@$srv reverso ${IP[$s]} -> $r" || falha "@$srv reverso ${IP[$s]} -> '${r:-nada}' (esperado $s.$DOMINIO.)"
  done
done
dig +short @"$NS1IP" google.com A | grep -qE '^[0-9.]+$' && ok "ns1 resolve nomes externos (encaminhador)" || falha "ns1 não resolve google.com"
dig @"$NS1IP" "$DOMINIO" AXFR +time=2 +tries=1 | grep -q "IN[[:space:]]*SOA" \
  && aviso "ns1 entrega a zona inteira (AXFR) para o gw: libere só para o ns2" || ok "AXFR negado para quem não é o ns2"
# Visão externa: consulta saindo com o IP externo do gw
r=$(dig +short +time=2 +tries=1 -b "$GWEXT" @"$NS1IP" "www.$DOMINIO" A | tail -1)
if [[ "$r" == "$GWEXT" ]]; then
  ok "Visão externa: www.$DOMINIO -> $GWEXT (IP externo do gw)"
  r=$(dig +time=2 +tries=1 -b "$GWEXT" @"$NS1IP" "ldap.$DOMINIO" A | grep -o 'status: [A-Z]*')
  [[ "$r" == "status: NXDOMAIN" ]] && ok "Visão externa: ldap.$DOMINIO não existe (NXDOMAIN)" || falha "Visão externa: ldap.$DOMINIO responde ($r)"
elif [[ -n "$r" ]]; then
  aviso "Visão externa: www.$DOMINIO -> $r (esperado $GWEXT). Confirme pela VPN: dig www.$DOMINIO"
else
  aviso "Visão externa não testada daqui. Confirme pela VPN: dig www.$DOMINIO (esperado $GWEXT) e dig ldap.$DOMINIO (NXDOMAIN)"
fi
r=$(getent hosts "www.$DOMINIO" | awk '{print $1; exit}')
[[ "$r" == "$WWWIP" ]] && ok "O gw resolve www.$DOMINIO pelo DNS interno ($r)" \
  || aviso "O gw resolve www.$DOMINIO como '${r:-nada}' (com o DNS do grupo seria $WWWIP)"

################################################################################
# 7. LDAP e login unificado
################################################################################
secao "7. LDAP e login unificado com $MEMBRO"
uids=$(ldapsearch -x -LLL -H "ldap://$LDAPIP" -b "$BASEDN" "(objectClass=posixAccount)" uid 2>/dev/null | awk '/^uid:/{print $2}' | xargs)
for m in "${MEMBROS[@]}" "$NOVATO"; do
  [[ " $uids " == *" $m "* ]] && ok "ldapsearch lista $m" || falha "ldapsearch não lista $m"
done
if [[ -z "$MEMBRO_SENHA" ]]; then
  aviso "Sem a senha de $MEMBRO: testes de login não executados"
else
  for s in gw ns1 ns2 www bd samba ldap; do
    alvo=${IP[$s]}; [[ $s == gw ]] && alvo=127.0.0.1
    out=$(ssh_cmd "$alvo" "$MEMBRO" "$MEMBRO_SENHA" \
      'echo "@@G $(id -nG)"; test -d "$HOME" && echo "@@HOME"; sudo -S -p "" -v 2>/dev/null && echo "@@SUDO"' \
      <<<"$MEMBRO_SENHA" 2>/dev/null)
    if [[ "$out" != *"@@G"* ]]; then
      falha "[$s] ssh $MEMBRO@$s recusado (senha do LDAP)"
      continue
    fi
    msg="ssh $MEMBRO@$s com a senha do LDAP"
    [[ "$out" == *" $GRUPO_LDAP"* || "$out" == *"@@G $GRUPO_LDAP"* ]] && msg+=", grupo $GRUPO_LDAP" || { falha "[$s] $MEMBRO sem o grupo $GRUPO_LDAP"; continue; }
    [[ "$out" == *"@@HOME"* ]] && msg+=", home criado" || aviso "[$s] home de $MEMBRO não existe"
    [[ "$out" == *"@@SUDO"* ]] && ok "[$s] $msg e sudo" || falha "[$s] $msg, mas sudo negado"
  done
fi

################################################################################
# 8. Samba
################################################################################
secao "8. Servidor de arquivos (Samba)"
smbclient "//$SAMBAIP/publico" -N -c ls >/dev/null 2>&1 && ok "Convidado lê o [publico]" || falha "Convidado não lê o [publico]"
if [[ -n "$MEMBRO_SENHA" ]]; then
  printf 'username = %s\npassword = %s\n' "$MEMBRO" "$MEMBRO_SENHA" > "$TMPD/smb.auth"; chmod 600 "$TMPD/smb.auth"
  teste="validacao-$(date +%s).txt"; echo "validacao" > "$TMPD/$teste"
  if smbclient "//$SAMBAIP/$SHARE" -A "$TMPD/smb.auth" -c "lcd $TMPD; put $teste" >/dev/null 2>&1; then
    ok "$MEMBRO grava no [$SHARE]"
    dono=$(ssh_cmd "$SAMBAIP" "$MEMBRO" "$MEMBRO_SENHA" "stat -c '%U:%G' /srv/arquivos/$SHARE/$teste" </dev/null 2>/dev/null)
    [[ "$dono" == "$MEMBRO:$GRUPO_LDAP" ]] && ok "Arquivo gravado pertence a $MEMBRO:$GRUPO_LDAP" \
      || falha "Arquivo gravado pertence a '${dono:-?}' (esperado $MEMBRO:$GRUPO_LDAP)"
    smbclient "//$SAMBAIP/$SHARE" -A "$TMPD/smb.auth" -c "del $teste" >/dev/null 2>&1
  else
    falha "$MEMBRO não grava no [$SHARE]"
  fi
else
  aviso "Sem a senha de $MEMBRO: escrita no [$SHARE] não testada"
fi
if [[ -n "$NOVATO_SENHA" ]]; then
  printf 'username = %s\npassword = %s\n' "$NOVATO" "$NOVATO_SENHA" > "$TMPD/smbn.auth"; chmod 600 "$TMPD/smbn.auth"
  smbclient "//$SAMBAIP/$SHARE" -A "$TMPD/smbn.auth" -c ls >/dev/null 2>&1 \
    && falha "$NOVATO entra no [$SHARE] (deveria ser negado)" || ok "$NOVATO negado no [$SHARE]"
fi

################################################################################
# 9. Web
################################################################################
secao "9. Servidor web e banco"
pag=$(curl -s -m 5 -H "Host: www.$DOMINIO" "http://$WWWIP/")
if grep -qi "mariadb" <<<"$pag" && ! grep -qiE "erro|error|falha" <<<"$pag"; then
  ok "Página inicial conectada ao MariaDB"
elif [[ -n "$pag" ]]; then
  falha "Página inicial sem a conexão com o MariaDB: $(sed 's/<[^>]*>//g' <<<"$pag" | grep -iE 'mariadb|erro|error' | head -1 | xargs | cut -c1-100)"
else
  falha "www não respondeu à página inicial"
fi
c=$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "Host: www.$DOMINIO" "http://$WWWIP/admin/")
[[ "$c" == 401 ]] && ok "/admin sem senha: 401" || falha "/admin sem senha: $c (esperado 401)"
if [[ -n "$MEMBRO_SENHA" ]]; then
  printf 'machine %s login %s password %s\n' "$WWWIP" "$MEMBRO" "$MEMBRO_SENHA" > "$TMPD/netrc"; chmod 600 "$TMPD/netrc"
  c=$(curl -s -m 5 -o /dev/null -w '%{http_code}' --netrc-file "$TMPD/netrc" -H "Host: www.$DOMINIO" "http://$WWWIP/admin/")
  [[ "$c" == 200 ]] && ok "/admin com $MEMBRO: 200" || falha "/admin com $MEMBRO: $c (esperado 200)"
fi
if [[ -n "$NOVATO_SENHA" ]]; then
  printf 'machine %s login %s password %s\n' "$WWWIP" "$NOVATO" "$NOVATO_SENHA" > "$TMPD/netrcn"; chmod 600 "$TMPD/netrcn"
  c=$(curl -s -m 5 -o /dev/null -w '%{http_code}' --netrc-file "$TMPD/netrcn" -H "Host: www.$DOMINIO" "http://$WWWIP/admin/")
  [[ "$c" == 401 ]] && ok "/admin com $NOVATO: 401 (fora do $GRUPO_LDAP)" || falha "/admin com $NOVATO: $c (esperado 401)"
fi

################################################################################
# 10. SFTP restrito
################################################################################
secao "10. SFTP restrito do $NOVATO"
if [[ -n "$NOVATO_SENHA" ]]; then
  out=$(ssh_cmd "$WWWIP" "$NOVATO" "$NOVATO_SENHA" 'echo @@SHELL' </dev/null 2>&1)
  [[ "$out" == *"@@SHELL"* ]] && falha "$NOVATO abre terminal por SSH no www" || ok "SSH do $NOVATO recusado (só SFTP)"
  teste="validacao-$(date +%s).txt"; echo "validacao" > "$TMPD/$teste"
  out=$(printf 'pwd\nls /\ncd arquivos\nlcd %s\nput %s\nls\nrm %s\nbye\n' "$TMPD" "$teste" "$teste" \
        | SSHPASS="$NOVATO_SENHA" sshpass -e sftp -oBatchMode=no "${SSH_OPTS[@]}" -o PubkeyAuthentication=no -b - "$NOVATO@$WWWIP" 2>&1)
  if [[ "$out" == *"Removing"*"$teste"* ]]; then
    ok "$NOVATO envia arquivo por SFTP para arquivos/"
    grep -qE '(^|[[:space:]])etc([[:space:]]|$)' <<<"$out" && falha "$NOVATO enxerga o / do sistema (chroot não aplicado)" \
      || ok "$NOVATO preso à própria pasta (chroot)"
  else
    falha "SFTP do $NOVATO falhou: $(grep -iE 'denied|fail|error|refused|closed' <<<"$out" | head -1)"
  fi
else
  aviso "Sem a senha do $NOVATO: SFTP restrito não testado"
fi

################################################################################
# Resumo
################################################################################
TOTAL=$((PASSED + FAILED))
echo ""
echo "==============================================================="
echo " RESUMO — Grupo $GRUPO ($DOMINIO)"
printf ' %-48s %6s %6s %6s\n' "Seção" "Passou" "Falhou" "Avisos"
for s in "${ORDEM_SECOES[@]}"; do
  printf ' %-48s %6s %6s %6s\n' "${s:0:48}" "${S_OK[$s]}" "${S_FALHA[$s]}" "${S_AVISO[$s]}"
done
echo " ---------------------------------------------------------------"
echo "   Passou: $PASSED   Falhou: $FAILED   Avisos: $WARNINGS"
[[ $TOTAL -gt 0 ]] && echo "   Aproveitamento: $((PASSED * 100 / TOTAL))%"
if [[ $FAILED -eq 0 ]]; then
  echo -e "   ${GREEN}Resultado: todos os testes passaram${NC}"
else
  echo -e "   ${RED}Resultado: revisar os itens que falharam${NC}"
fi
echo " Testes que o script não faz (fazer na apresentação):"
echo "   - pela VPN: dig www.$DOMINIO (-> $GWEXT), página web, Samba e sftp -P 2222 pelo nome;"
echo "   - troca de senha com ldappasswd e novo login em todas as VMs;"
echo "   - parar o named do ns1 e resolver nomes só com o ns2;"
echo "   - cadastrar um registro no /admin e conferir com SELECT no bd."
echo " Relatório salvo em: $(pwd)/$ARQ"
echo "==============================================================="

sleep 1   # deixa o tee terminar de gravar o relatório
[[ $FAILED -eq 0 ]]
