# Практична частина 06. Моделювання відмови Primary

**Курс:** Адміністрування та захист баз даних  
**Середовище:** kind · Kubernetes · PostgreSQL 18.x  
**Попередній етап:** [Part 05 — доступ до Primary через Service](../part05/README.md)  
**Поточний етап:** 6 із 9 — дослідження відмови без автоматичного переключення.

## 1. Мета заняття

На попередніх етапах ми створили два PostgreSQL-екземпляри на різних worker-вузлах, організували фізичну асинхронну реплікацію та надали клієнту стабільну адресу postgres-primary.

Тепер вимкнемо worker-вузол, на якому працює Primary, і дослідимо:

- як Kubernetes виявляє недоступність Node;
- що відбувається з Pod, локальним PV та EndpointSlice;
- як реагують клієнти і WAL receiver;
- чому Standby не стає Primary автоматично;
- чому перед promotion необхідно гарантувати, що старий Primary не прийматиме записи.

**Межі етапу:** у цій частині не виконуємо promotion, не запускаємо старий Primary та не перенаправляємо Service на Standby. Залишимо стенд у контрольованому стані відмови для Part 07.

## 2. Теорія

### 2.1. Відмова Pod і відмова Node

У Part 03 ми видаляли Pod. Worker-вузол залишався доступним, тому StatefulSet міг створити новий Pod із тим самим іменем і локальним PV.

У цьому експерименті вимкнемо цілий worker. Його локальна файлова система залишається в контейнері kind-node, але недоступна іншим worker. Тому простого пересоздання Pod недостатньо, щоб повернути Primary.

| Сценарій | Що відбувається | Чого це не гарантує |
|---|---|---|
| Завершення процесу PostgreSQL | kubelet може перезапустити контейнер | Безперервності активних TCP-сесій |
| Видалення Pod | StatefulSet створює заміну з тим самим логічним іменем та PVC | Появи нового Primary на іншому вузлі |
| Недоступність worker | Control plane виявляє втрату зв'язку; Pod і локальний том недоступні | Автоматичного відновлення локального PV на іншому worker |
| Promotion Standby | PostgreSQL виходить із recovery та стає доступним для запису | Безпечного переключення без fencing |

Kind реалізує вузли контейнерами Docker. Зупинка контейнера worker моделює втрату обчислювального вузла, але не фізичне руйнування диска. Це також не повна модель раптової втрати електроживлення: Docker спочатку намагається завершити контейнер штатно. Нас цікавить доступність сервісу та зміна стану Kubernetes, а не вимірювання crash durability.

### 2.2. Виявлення недоступності вузла

Kubelet регулярно передає control plane інформацію про стан Node і оновлює Lease. Якщо зв'язок зникає, control plane не відразу знає, чи вузол вимкнено, чи лише втрачено мережевий зв'язок.

Після періоду очікування Node може отримати Ready=Unknown (у kubectl get nodes відображається NotReady) та taint node.kubernetes.io/unreachable. Для Ready=False характерний taint node.kubernetes.io/not-ready.

Типово node-monitor-grace-period становить близько 50 секунд, а стандартні NoExecute tolerations для звичайних Pod — 300 секунд. Це різні інтервали: перший стосується виявлення проблеми, другий — реакції на taint. Залежно від версії, налаштувань та стану кластера спостереження можуть відрізнятися.

Pod на недоступному Node не обов'язково зникне одразу. Він може ще відображатися як Running, хоча фактично процес недоступний; пізніше можливі Unknown або Terminating. StatefulSet захищає унікальність ідентичності Pod, тому не варто примусово видаляти його об'єкт, сподіваючись, що це безпечно створить новий Primary.

### 2.3. Як реагують Service та PostgreSQL

![Стан системи після зупинки worker Primary](diagrams/primary-failure.svg)

[Відкрити схему окремо](diagrams/primary-failure.svg)

Service postgres-primary має selector app=postgres-stateful, postgres-role=primary. Після втрати вузла мережева доступність може зникнути раніше, ніж оновиться EndpointSlice. Коли буде оновлено готовність Pod, endpoint зазвичай стане неготовим або зникне. ClusterIP та DNS-ім'я Service залишаться.

Standby postgres-1 може продовжувати обслуговувати SELECT на доступному стані БД. WAL receiver більше не отримує новий WAL і після виявлення розриву намагатиметься знову підключитися до postgres-0. Це не призводить до автоматичного promotion.

ReadinessProbe у нашому StatefulSet перевіряє, чи PostgreSQL приймає з'єднання. Hot Standby може залишатися Ready навіть без з'єднання з Primary.

### 2.4. Fencing та split-brain

![Відмова, виявлення та блокування старого Primary](diagrams/failure-states.svg)

[Відкрити схему окремо](diagrams/failure-states.svg)

Необхідно розрізняти:

- **недоступність** — клієнт не може встановити зв'язок із сервером;
- **виявлення відмови** — контролер або моніторинг визначає, що вузол недоступний;
- **fencing** — гарантоване блокування можливості старого Primary приймати записи;
- **promotion** — перетворення Standby на новий Primary.

Мережева відмова не доводить, що сервер припинив роботу. Якщо адміністратор помилково виконає promotion, поки старий Primary все ще доступний частині клієнтів, виникає split-brain: два незалежні сервери отримують записи та створюють різні історії WAL.

У навчальному стенді ми можемо безпосередньо перевірити Docker-контейнер worker та залишити його зупиненим. Це ручне блокування старого Primary на рівні лабораторної інфраструктури, а не production-механізм fencing. Не допускайте автоматичного або ручного повторного запуску цього контейнера до безпечного відновлення топології. Зміна мітки Service, cordon або відсутність ping не є самостійними доказами fencing.

## 3. Підготовка до відмови

Всі команди виконуємо з кореня репозиторію на хості, де працює Docker kind-кластера. Команди зі змінними наведені для Bash (Linux, macOS, WSL із доступом до того самого Docker). Для PowerShell використовуйте відповідні імена вузлів у командах вручну.

Передумова: повністю виконано [Part 05](../part05/README.md).

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl config current-context
kind get nodes --name pg-ha-lab
kubectl get nodes -o wide
kubectl get pods -n postgres-lab -L postgres-role -o wide
kubectl get pvc -n postgres-lab
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o wide
~~~

Очікуємо контекст kind-pg-ha-lab, один control-plane, два Ready worker, Pod postgres-0 і postgres-1 на різних worker, готовий postgres-client та один готовий endpoint Service postgres-primary.

### 3.1. Перевірка ролей і стану реплікації

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-0 -- psql -U labadmin -d labdb -c "SELECT pg_is_in_recovery(), current_setting('transaction_read_only');"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT pg_is_in_recovery(), current_setting('transaction_read_only');"
kubectl exec -n postgres-lab postgres-0 -- psql -U labadmin -d labdb -c "SELECT application_name, state, sync_state, replay_lsn FROM pg_stat_replication;"
kubectl exec -n postgres-lab postgres-client -- psql -X -w -c "SELECT inet_server_addr(), pg_is_in_recovery();"
~~~

| Перевірка | Очікуваний результат |
|---|---|
| postgres-0 | recovery=f, read_only=off |
| postgres-1 | recovery=t, read_only=on |
| pg_stat_replication | postgres-1, streaming, async |
| postgres-primary | Підключення до IP postgres-0 |

Якщо вихідний стан не відповідає очікуваному, не переходьте до вимкнення вузла.

### 3.2. Визначення фактичних worker

Не припускайте, що postgres-0 завжди розміщений на worker з певним суфіксом. Scheduler міг вибрати зворотний порядок.

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
PRIMARY_NODE=$(kubectl get pod postgres-0 -n postgres-lab -o jsonpath='{.spec.nodeName}')
STANDBY_NODE=$(kubectl get pod postgres-1 -n postgres-lab -o jsonpath='{.spec.nodeName}')
printf 'Primary worker: %s\nStandby worker: %s\n' "$PRIMARY_NODE" "$STANDBY_NODE"
~~~

Збережіть обидва імені для Part 07. Переконайтеся, що це різні worker-контейнери pg-ha-lab-worker і pg-ha-lab-worker2 (порядок може відрізнятися). Control-plane не вимикаємо.

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
docker context show
docker inspect --format '{{.Name}} {{.State.Status}} {{index .Config.Labels "io.x-k8s.kind.cluster"}}' "$PRIMARY_NODE" "$STANDBY_NODE"
~~~

Обидва контейнери мають бути running, із міткою кластера pg-ha-lab. Якщо Docker не знаходить вузли або імена не збігаються, перевірте Docker context.

Відтепер команди зі змінними NODE виконуйте в тому самому Bash-терміналі. В інших терміналах використовуйте фактичні імена.

### 3.3. Клієнт на доступному worker

Клієнт повинен залишатися доступним після вимкнення Primary. Перевіримо, де розташовано postgres-client:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pod postgres-client -n postgres-lab -o wide
kubectl cordon "$PRIMARY_NODE"
~~~

Cordon забороняє нове звичайне розміщення Pod на цьому worker, але не зупиняє вже запущений PostgreSQL. Це лише підготовка до експерименту, не fencing.

Якщо postgres-client знаходиться на PRIMARY_NODE, штатно видаліть тільки клієнтський Pod і створіть його заново з Part 05:

~~~bash
# Видаляємо лише вказаний лабораторний Pod для контрольованої перевірки.
kubectl delete pod postgres-client -n postgres-lab --wait=true
kubectl apply -f part05/manifests/02-client.yaml
kubectl wait -n postgres-lab --for=condition=Ready pod/postgres-client --timeout=180s
~~~

Якщо клієнт уже на іншому worker, ці три команди не потрібні.

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pod postgres-client -n postgres-lab -o wide
kubectl get pods -n kube-system -l k8s-app=kube-dns -o wide
kubectl exec -n postgres-lab postgres-client -- psql -X -w -c "SELECT 1;"
~~~

Переконайтеся, що postgres-client працює на живому worker, відмінному від PRIMARY_NODE, і в кластері є готовий CoreDNS Pod поза worker Primary. Якщо усі DNS-репліки розташовані на worker Primary, до вимкнення дочекайтеся доступної DNS-репліки на іншому вузлі (за потреби штатно видаліть один CoreDNS Pod із PRIMARY_NODE командою kubectl delete pod -n kube-system з його фактичним іменем та дочекайтеся готової заміни на доступному вузлі; не видаляйте обидва Pod одночасно). Інакше експеримент буде змішувати втрату DNS із втратою PostgreSQL.

## 4. Крок 1. Контрольна транзакція перед відмовою

Запишемо контрольний рядок через клієнтський Service:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-client -- psql -X -w -c "INSERT INTO client_probe(message) VALUES ('part06-before-failure') RETURNING id,message,created_at;"
kubectl exec -n postgres-lab postgres-client -- psql -X -w -c "SELECT pg_current_wal_lsn() AS before_failure_lsn;"
~~~

Запишіть ID контрольного рядка і позицію WAL у нотатки. Якщо експеримент повторюється, важливий саме ID останнього вставленого рядка, а не тільки текст повідомлення.

Переконайтеся, що контрольна транзакція вже відтворена на Standby:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT id,message,created_at FROM client_probe ORDER BY id DESC LIMIT 5;"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT pg_last_wal_receive_lsn() AS received, pg_last_wal_replay_lsn() AS replayed;"
~~~

Дочекайтеся появи конкретного ID; за можливості порівняйте replay LSN з before_failure_lsn (та сама timeline). Збережіть значення для Part 08. Після цього не запускайте інші операції запису, доки не буде виконано наступні етапи.

Це контрольований експеримент: ми свідомо дочекалися реплікації саме тестового рядка. Його наявність після promotion не буде доказом нульового RPO для всіх асинхронно реплікованих транзакцій.

## 5. Крок 2. Спостереження в реальному часі

Відкрийте три додаткові термінали. Вони не змінюють стан системи.

**Термінал A — стан вузлів:**

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get nodes -w
~~~

**Термінал B — стан Pod, включно з готовністю:**

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pods -n postgres-lab -l app=postgres-stateful -o wide -w
~~~

**Термінал C — клієнтські запити:**

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-client -- sh -c 'for i in $(seq 1 25); do date -u +%T; timeout 8s psql -X -w -c "SELECT inet_server_addr(), pg_is_in_recovery();" || echo "CLIENT ERROR"; sleep 2; done'
~~~

Кожна ітерація створює нове TCP-з'єднання через Service. PGCONNECT_TIMEOUT=3 із Part 05 обмежує очікування встановлення з'єднання, а timeout 8s додатково обмежує час роботи локального psql у клієнтському контейнері. Лічильник спроб обмежений, тому спостереження завершується самостійно. Для повторного спостереження запустіть команду ще раз.

Це не тест автоматичного retry транзакцій: виконуємо лише безпечні SELECT-запити.

За бажанням відкрийте ще один термінал:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o wide -w
~~~

## 6. Крок 3. Моделювання відмови worker Primary

Поверніться до основного термінала з PRIMARY_NODE та STANDBY_NODE. Ще раз перевірте імена.

**Увага:** наступна команда зупиняє Docker-контейнер worker і всі його Pod. Виконуйте лише в ізольованому kind-кластері pg-ha-lab. Не зупиняйте control-plane або worker Standby.

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
printf 'Stop: %s; keep running: %s\n' "$PRIMARY_NODE" "$STANDBY_NODE"
~~~

Далі виконайте перевірену команду з захистом від випадкового вимкнення іншого вузла:

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
if [ "$(kubectl config current-context)" = kind-pg-ha-lab ] &&
   [ "$PRIMARY_NODE" != "$STANDBY_NODE" ] &&
   { [ "$PRIMARY_NODE" = pg-ha-lab-worker ] || [ "$PRIMARY_NODE" = pg-ha-lab-worker2 ]; } &&
   { [ "$STANDBY_NODE" = pg-ha-lab-worker ] || [ "$STANDBY_NODE" = pg-ha-lab-worker2 ]; } &&
   [ "$(docker inspect --format '{{index .Config.Labels "io.x-k8s.kind.cluster"}}' "$PRIMARY_NODE")" = pg-ha-lab ] &&
   [ "$(docker inspect --format '{{.State.Running}}' "$STANDBY_NODE")" = true ]; then
    date -u
    docker stop --timeout 10 "$PRIMARY_NODE"
else
    echo "STOP CANCELLED: verify context and worker names"
fi
~~~

Підтвердьте, що worker справді зупинено:

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
docker inspect --format '{{.Name}} running={{.State.Running}} status={{.State.Status}}' "$PRIMARY_NODE" "$STANDBY_NODE"
~~~

Очікуваний стан:

~~~text
/pg-ha-lab-worker  running=false status=exited
/pg-ha-lab-worker2 running=true  status=running
~~~

Імена можуть бути у зворотному порядку. Якщо Primary worker досі running, відмову не змодельовано; не переходьте до подальших етапів. **Не видаляйте контейнер командою docker rm і не видаляйте PVC або Node.**

## 7. Крок 4. Аналіз поведінки Kubernetes

### 7.1. Вузол і Pod

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get nodes
kubectl get pods -n postgres-lab -L postgres-role -o wide
kubectl get statefulset postgres -n postgres-lab
kubectl describe node "$PRIMARY_NODE"
~~~

Стан Node не змінюється синхронно з docker stop. Зазвичай через десятки секунд kubelet перестає оновлювати Lease, control plane позначає вузол NotReady. Через cordon у виводі також може бути SchedulingDisabled. Це окрема ознака, а не свідчення відмови.

Pod postgres-0 може ще відображатися у Kubernetes API, іноді як Running або пізніше як Unknown/Terminating. Readiness і statefulset readyReplicas можуть змінитися із затримкою. Не чекаємо обов'язкового видалення Pod з API.

Перегляньте Lease та події:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get lease "$PRIMARY_NODE" -n kube-node-lease -o yaml
kubectl get events -n postgres-lab --sort-by=.metadata.creationTimestamp
~~~

Знайдіть renewTime та перевірте, що він перестав оновлюватися. У подіях можуть з'явитися повідомлення про NodeNotReady або taint-based eviction.

### 7.2. Постійне сховище

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pvc data-postgres-0 -n postgres-lab
kubectl get pv
~~~

PVC data-postgres-0 зазвичай залишиться Bound. Це не показник того, що том доступний для іншого worker. Знайдіть пов'язаний PV і командою kubectl describe pv з його фактичним іменем перевірте Node Affinity.

Local-path PV прив'язано до worker, який тепер зупинено. StatefulSet не перетворює local-path на мережеве чи репліковане сховище. Він не може просто підключити старий PGDATA на другому worker.

### 7.3. Service та EndpointSlice

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get svc postgres-primary -n postgres-lab -o wide
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o "custom-columns=NAME:.metadata.name,POD:.endpoints[*].targetRef.name,IP:.endpoints[*].addresses[*],READY:.endpoints[*].conditions.ready"
~~~

Одразу після відмови в EndpointSlice може ще бути стара адреса з ready=true. Це застарілий стан API, а не доказ працездатності backend. Повторіть перевірку після переходу Node у NotReady.

Очікуємо, що endpoint Primary стане ready=false або зникне. Сам Service та його ClusterIP не повинні зникнути. Standby не стане новим endpoint цього Service, бо має мітку postgres-role=standby.

Не очікуємо строго фіксованого часу переходу. Якщо Kubernetes API ще не оновив стан, зафіксуйте це як частину експерименту.

## 8. Крок 5. Спостерігаємо поведінку PostgreSQL та клієнтів

### 8.1. Клієнтські підключення

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-client -- getent hosts postgres-primary
kubectl exec -n postgres-lab postgres-client -- timeout 8s psql -X -w -c "SELECT 1;"
~~~

За працездатного DNS ім'я postgres-primary продовжує мапитися у ClusterIP. Новий SQL-сеанс не встановлюється. Можливі повідомлення connection timed out, connection refused чи інша мережева помилка залежно від поточного стану dataplane. Якщо timeout припинив psql, код завершення може бути 124.

Перевірка SELECT не є вимірюванням долі попередньої транзакції. Якщо вже встановлена сесія втрачена під час COMMIT, із самого факту розриву клієнт не завжди може визначити результат транзакції. Повторний запис без перевірки чи ідемпотентності може створити дублікати — це тема Part 08.

### 8.2. Standby після втрати Primary

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT pg_is_in_recovery(), current_setting('transaction_read_only');"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT status, sender_host, slot_name, latest_end_lsn FROM pg_stat_wal_receiver;"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT pg_last_wal_receive_lsn() AS received, pg_last_wal_replay_lsn() AS replayed;"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SHOW wal_receiver_timeout;"
kubectl logs postgres-1 -n postgres-lab --tail=50
~~~

Очікуємо recovery=t, read_only=on. WAL receiver може короткий час відображатися як streaming, доки не виявить обрив. Після розриву запит до pg_stat_wal_receiver може повернути 0 рядків; при повторних спробах підключення стан логів змінюватиметься. Це нормально для відсутнього джерела WAL. Типовий wal_receiver_timeout — 60 секунд, але фактичне значення перевіряємо SHOW.

Standby може ще відтворювати вже отримані WAL-записи. Після їх відтворення replay LSN перестане просуватися за відсутності нових записів WAL.

Перевіримо доступність контрольного рядка:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT id,message,created_at FROM client_probe ORDER BY id DESC LIMIT 5;"
~~~

Раніше підтверджений на Standby контрольний рядок має бути доступним для читання. Його ID знадобиться у Part 08.

### 8.3. Негативна перевірка запису

Спробуємо виконати запис безпосередньо на Standby. Для цього **не змінюємо** мітки або Service:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-client -- psql -X -w -h postgres-1.postgres-headless -c "INSERT INTO client_probe(message) VALUES ('part06-standby-write-test');"
~~~

Очікувана помилка:

~~~text
ERROR: cannot execute INSERT in a read-only transaction
~~~

Це ключове спостереження: дані на Standby є, PostgreSQL доступний для читання, але запис через postgres-primary недоступний. Фізична реплікація вже забезпечила копію даних, проте не виконала автоматичний failover.

## 9. Крок 6. Фіксація безпечного вихідного стану для Part 07

Для майбутнього ручного переключення додатково приберемо мітку primary зі старого Pod, якщо він досі існує. Робимо це **після** спостереження природної реакції EndpointSlice, а не замість нього.

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
if kubectl get pod postgres-0 -n postgres-lab >/dev/null 2>&1; then
    kubectl label pod postgres-0 -n postgres-lab postgres-role-
fi
kubectl get pods -n postgres-lab -l app=postgres-stateful,postgres-role=primary
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o wide
~~~

Очікуємо відсутність Pod із міткою primary та відсутність готових backend. Існування порожнього EndpointSlice є нормальною поведінкою. Зачекайте на оновлення контролера.

Знову перевірте Docker і роль Standby:

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
docker inspect --format '{{.Name}} running={{.State.Running}} status={{.State.Status}}' "$PRIMARY_NODE" "$STANDBY_NODE"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT pg_is_in_recovery();"
kubectl get pod postgres-client -n postgres-lab -o wide
~~~

**Фіксуємо стан:**

| Компонент | Стан наприкінці Part 06 |
|---|---|
| Worker старого Primary | Зупинений Docker-контейнер; cordoned |
| postgres-0 | Не працює; об'єкт Pod може залишатися |
| PVC data-postgres-0 | Збережено на старому worker |
| postgres-1 | Hot Standby, recovery=true; read-only |
| postgres-primary | Service існує, готових backend немає |
| postgres-client | Працює на доступному worker |
| Контрольний рядок | Уже відтворений на Standby до відмови |

Зупиніть watch у додаткових терміналах (Ctrl+C). Не запускайте старий worker, не виконуйте pg_promote(), не змінюйте мітку postgres-1 на primary, не масштабуйте StatefulSet (Ordinal 1 може бути видалено при scale down), не застосовуйте force delete до postgres-0.

У Part 07 спочатку повторно перевіримо fencing старого Primary, потім виконаємо promotion та направимо клієнтський Service на новий Primary.

## 10. Діагностика

| Спостереження | Пояснення / дія |
|---|---|
| Node ще Ready, а запити вже не працюють | Control plane ще не виявив відсутність heartbeat. Перевірте docker inspect та зачекайте |
| Pod postgres-0 ще Running | API може містити застарілий стан недоступного вузла; це не доказ роботи процесу |
| PVC Bound | Прив'язка PVC до PV збережена; локальний диск все ще залежить від зупиненого worker |
| postgres-client недоступний | Перевірте, чи його розташовано поза worker Primary перед експериментом |
| DNS-ім'я не розв'язується | Перевірте CoreDNS; це окрема відмова від недоступності PostgreSQL |
| postgres-1 Ready, але pg_stat_wal_receiver порожній | PostgreSQL доступний для читання, але втратив джерело WAL |
| Старий worker несподівано running | Не виконуйте promotion. Повторно встановіть контрольоване блокування і перевірте фактичний стан |

## 11. Якщо потрібно перервати експеримент

Цей розділ **лише для випадку, коли promotion ще не виконувався**. Не використовуйте його після Part 07.

Якщо вирішили не переходити до failover, перевірте, що postgres-1 досі у recovery:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT pg_is_in_recovery();"
~~~

Продовжуйте лише при true. У тому самому терміналі, де визначено PRIMARY_NODE:

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
docker start "$PRIMARY_NODE"
kubectl wait --for=condition=Ready "node/$PRIMARY_NODE" --timeout=180s
kubectl uncordon "$PRIMARY_NODE"
kubectl get pods -n postgres-lab -l app=postgres-stateful -o wide
~~~

Дочекайтеся, поки postgres-0 буде Ready. Якщо Pod відновлюється після eviction, це може потребувати додаткового часу. Потім перевірте реальний стан обох серверів та реплікацію:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-0 -- psql -U labadmin -d labdb -c "SELECT pg_is_in_recovery(), current_setting('transaction_read_only');"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT pg_is_in_recovery();"
kubectl exec -n postgres-lab postgres-0 -- psql -U labadmin -d labdb -c "SELECT application_name, state FROM pg_stat_replication;"
~~~

Лише якщо postgres-0 — Primary, postgres-1 — Standby і streaming відновлено:

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl label pod postgres-0 -n postgres-lab postgres-role=primary --overwrite
kubectl label pod postgres-1 -n postgres-lab postgres-role=standby --overwrite
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o wide
kubectl exec -n postgres-lab postgres-client -- psql -X -w -c "SELECT inet_server_addr(), pg_is_in_recovery();"
~~~

Дочекайтеся оновлення EndpointSlice. Якщо streaming не відновлюється, перевірте логи та стан слота postgres_1 на Primary. Не намагайтеся відновити працездатність маркуванням обох Pod як primary.

## 12. Контрольні запитання

1. Чому зупинка worker відрізняється від видалення Pod?
2. Чому Node може ще відображатися Ready після відмови?
3. Чому PVC у стані Bound не гарантує доступності локального сховища?
4. Що станеться з ClusterIP Service, коли всі його backend недоступні?
5. Чому Standby Ready, хоча він більше не отримує WAL?
6. Чому Kubernetes не виконує promotion?
7. Чому недоступність старого Primary не доводить, що він не приймає записи?
8. Чим fencing відрізняється від cordon і видалення мітки?
9. Чому контрольний рядок, який був відтворений до відмови, не доводить нульового RPO?

## 13. Документація

- [kind — Kubernetes in Docker](https://kind.sigs.k8s.io/)
- [Kubernetes — Node Status](https://kubernetes.io/docs/reference/node/node-status/)
- [Kubernetes — Taints and Tolerations](https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/)
- [Kubernetes — Force Delete StatefulSet Pods](https://kubernetes.io/docs/tasks/run-application/force-delete-stateful-set-pod/)
- [Kubernetes — EndpointSlices](https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/)
- [PostgreSQL 18 — Log-Shipping Standby Servers](https://www.postgresql.org/docs/18/warm-standby.html)
- [PostgreSQL 18 — Replication Settings](https://www.postgresql.org/docs/18/runtime-config-replication.html)
- [Docker — docker container stop](https://docs.docker.com/reference/cli/docker/container/stop/)
