#!/bin/bash
# Checks that all 12 TeaStore modes work on the Java version set in the committed
# Dockerfile, for example after updating Java, Tomcat, Kieker or OpenTelemetry.
# In each mode it starts TeaStore, shops 10 times (login, browse, cart, order, logout)
# and checks that the monitoring agent is attached and recording.
# This is a functional test, not a performance measurement.
#
# Usage: tools/test-all-modes.sh            (all modes)
#        tools/test-all-modes.sh MODE_NAME  (one or more modes)
# Results: ~/teastore-mode-tests/java<version>/
#
# Commit your changes first: startContainers.sh resets the Dockerfile, start.sh and pom.xml.
# Existing TeaStore, Zipkin, Elasticsearch and Kieker receiver containers are removed.

cd "$(dirname "$0")/.." || exit 1
source executionControl/functions.sh
V=$(git show HEAD:utilities/tools.descartes.teastore.dockerbase/Dockerfile | grep -oP "^FROM.*(jdk|jre)\K[0-9]+")
URL=http://localhost:8080/tools.descartes.teastore.webui
IP=$(hostname -I | awk '{print $1}')
DIR=~/teastore-mode-tests/java$V; OUT=$DIR/results.txt; LOGS=$DIR/logs; mkdir -p $LOGS

containers() {
  for x in $(docker ps -aq); do
    docker inspect -f '{{.Id}} {{.Config.Hostname}} {{.Name}}' $x
  done | awk '$2 ~ /^teastore-/ || $3 ~ /^\/(kieker-receiver-1|zipkin|elasticsearch)$/ {print $1}'
}
removeContainers() { local ids=$(containers); [ -z "$ids" ] || docker rm -f $ids >/dev/null; }
cleanup() { removeContainers; resetInstrumentationFiles 2>/dev/null; }
trap cleanup EXIT
trap 'exit 130' INT TERM

removeContainers
for port in 1111 2222 3306 3333 4444 8080 10000; do
  if ss -tln | grep -q ":$port "; then
    echo "Port $port is already in use. Free it and try again."; exit 1
  fi
done

echo "Testing Java $V"
size() { docker run --rm -v "$PWD/kieker-results":/r alpine sh -c 'find /r -type f -exec stat -c %s {} +' | awk '{s+=$1} END {print s+0}'; }
net()  { docker run --rm --network container:$1 alpine cat /proc/net/dev | awk '/eth0/{print $2}'; }
measure() { case $1 in *_TCP) net kieker-receiver-1;; *ZIPKIN*) net zipkin;; *) size;; esac; }
failed=0
MODES=${@:-NO_INSTRUMENTATION KIEKER_ASPECTJ_TEXT KIEKER_BYTEBUDDY_TEXT KIEKER_ASPECTJ_BINARY KIEKER_BYTEBUDDY_BINARY DEACTIVATED NOLOGGING KIEKER_ASPECTJ_TCP KIEKER_BYTEBUDDY_TCP OPENTELEMETRY_DEACTIVATED OPENTELEMETRY_ZIPKIN_MEMORY OPENTELEMETRY_ZIPKIN_ELASTIC}
step() { local want=$1 name=$2; shift 2; PAGE=$(curl -s -L -m 20 -b $JAR -c $JAR "$@"); grep -qF "$want" <<<"$PAGE" || { FAILED=$name; return 1; }; }
shop() {
  JAR=$(mktemp); FAILED=""
  step "category=" home "$URL/" &&
  cat=$(grep -oP 'category=\K[0-9]+' <<<"$PAGE" | head -1) &&
  step "You are logged in!" login -d "username=user1&password=password" "$URL/loginAction" &&
  step "data:image" category-images "$URL/category?category=$cat&page=1" &&
  p=$(grep -oP "name=[\"']productid[\"'] value=[\"']\K[0-9]+" <<<"$PAGE" | head -1) &&
  step "Add to Cart" product "$URL/product?id=$p" &&
  step "Proceed to Checkout" add-to-cart -d "addToCart=&productid=$p" "$URL/cartAction" &&
  step "Your cart is updated!" update-cart -d "updateCartQuantities=&orderitem_$p=2" "$URL/cartAction" &&
  step "Your order is confirmed!" checkout -d "confirm=&firstname=Jon&lastname=Snow&address1=Winterfell&address2=11111&cardtype=volvo&cardnumber=314159265359&expirydate=12/2030" "$URL/cartAction" &&
  step "You are logged out!" logout -d "logout=" "$URL/loginAction"
  rm -f $JAR; [ -z "$FAILED" ]
}
for m in $MODES; do
  echo "[$(date +%H:%M)] $m starting..."
  removeContainers
  timeout --foreground 1200 ./startContainers.sh $IP $m >$LOGS/$m-start.log 2>&1; rc=$?
  for i in 1 2 3 4 5; do
    sleep 60
    code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' $URL/status)
    off=$(curl -s -m 10 $URL/status | grep -c Offline)
    [ "$code" = 200 ] && [ "$off" = 0 ] && break
  done
  c=$(docker ps -qf ancestor=teastore-webui)
  java=$(docker exec $c java -version 2>&1 | grep -oE '"[0-9.]+"' | tr -d '"')
  env=$(docker exec $c cat /usr/local/tomcat/bin/setenv.sh 2>/dev/null)
  case "$env" in *opentelemetry/agent*) agent=OPENTELEMETRY;; *KIEKER_SIGNATURES*) agent=BYTEBUDDY;; *kieker/agent*) agent=ASPECTJ;; *) agent=NONE;; esac
  a=$(measure $m); ok=0; bad=""
  for i in $(seq 10); do if shop; then ok=$((ok+1)); else bad=$FAILED; fi; done
  sleep 10; b=$(measure $m)
  d=$(( ${b:-0} - ${a:-0} ))
  for x in $(containers); do n=$(docker inspect -f '{{.Config.Hostname}}' $x); docker logs $x >$LOGS/$m-$n.log 2>&1; done
  err=$(cat $LOGS/$m-teastore-*.log 2>/dev/null | grep -ciE "InaccessibleObject|UnsupportedClassVersion|SEVERE|weaver.*error")
  why=""
  [ $rc = 0 ] || why="$why start-failed($rc)"
  [ "$code" = 200 ] || why="$why status=$code"
  [ "$off" = 0 ] || why="$why offline=$off"
  [[ $java == $V* ]] || why="$why java=$java"
  [ $ok = 10 ] || why="$why shop-failed-at:$bad"
  [ "$err" = 0 ] || why="$why errors=$err"
  case $m in NO_INSTRUMENTATION) want=NONE;; *BYTEBUDDY*) want=BYTEBUDDY;; OPENTELEMETRY*) want=OPENTELEMETRY;; *) want=ASPECTJ;; esac
  [ $agent = $want ] || why="$why agent=$agent"
  case $m in
    NO_INSTRUMENTATION|DEACTIVATED|NOLOGGING) [ $d -lt 1000 ] || why="$why unexpected-recording";;
    OPENTELEMETRY_DEACTIVATED) ;;
    *) [ $d -gt 10000 ] || why="$why not-recording";;
  esac
  [ -z "$why" ] && r=WORKS || { r="CHECK:$why"; failed=1; }
  echo "$m | $r | java $java | agent $agent | status $code | offline $off | shop $ok/10 | errors $err | recorded +$d bytes" | tee -a $OUT
done
echo "DONE, results are in $DIR"
exit $failed
