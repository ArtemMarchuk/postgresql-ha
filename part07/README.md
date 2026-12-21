# Практична частина 07. Ручний failover PostgreSQL

**Курс:** Адміністрування та захист баз даних  
**Середовище:** kind · Kubernetes · PostgreSQL 18.x  
**Попередній етап:** [Part 06 — моделювання відмови Primary](../part06/README.md)  
**Поточний етап:** 7 із 9 — ручне переключення на Standby.

## 1. Мета заняття

У Part 06 ми зупинили worker з postgres-0. Копія бази на postgres-1 залишилася доступною для читання, проте клієнти втратили можливість виконувати записи через postgres-primary.

Тепер послідовно:

1. перевіримо, що старий Primary заблокований;
2. перевіримо стан відновлення та WAL на Standby;
3. виконаємо promotion за допомогою PostgreSQL;
4. перевіримо нову роль та timeline;
5. направимо клієнтський Service на новий Primary без зміни його DNS-імені;
6. підтвердимо можливість нового клієнтського з'єднання.

**Межі етапу:** комплексна перевірка збереження рядків та поведінки клієнтів буде у Part 08. Автоматизація і відновлення старого Primary як Standby тут не виконуються.

**Важливо:** після promotion старий Primary вже не можна просто запустити, як після звичайної зупинки. Він залишатиметься заблокованим до контрольованого відновлення або завершення лабораторної роботи.

## 2. Теорія

### 2.1. Failover та promotion — не одне й те саме

Promotion — операція PostgreSQL, яка завершує режим recovery на Standby і переводить його в режим Primary. Наприклад, за допомогою SQL-функції pg_promote() або утиліти pg_ctl promote.

Failover — повна процедура відновлення сервісу після відмови Primary. Вона охоплює виявлення проблеми, гарантію відсутності записів на старому Primary, вибір кандидата, promotion, зміну маршрутизації та перевірку працездатності клієнтів.

![Ручний failover: від недоступності до нового Primary](diagrams/manual-failover.svg)

[Відкрити схему окремо](diagrams/manual-failover.svg)

| Операція | Хто виконує в нашому стенді |
|---|---|
| Виявлення недоступності Node | Kubernetes; адміністратор спостерігає |
| Fencing старого Primary | Адміністратор, контроль Docker-контейнера worker |
| Вибір Standby та перевірка WAL | Адміністратор |
| Promotion | PostgreSQL за командою адміністратора |
| Перенаправлення клієнтів | Адміністратор змінює мітку Pod; Kubernetes оновлює EndpointSlice |
| Повторне підключення | Клієнтський застосунок |

У плановому switchover адміністратор має можливість узгоджено завершити записи на доступному Primary та дочекатися потрібної позиції WAL. У випадку аварійного failover Primary недоступний, тому такого завершального узгодження може не бути.

### 2.2. Що PostgreSQL робить при promotion

На Standby сервер фізично відтворює WAL отриманого кластера. Після запиту на promotion PostgreSQL завершує recovery, відтворюючи доступний WAL. У нашому стенді архів WAL не налаштований, тому відсутній на Standby WAL від недоступного Primary автоматично відновити неможливо.

Після завершення recovery:

- pg_is_in_recovery() повертає false;
- PostgreSQL більше не працює як WAL receiver для старого Primary;
- за звичайних налаштувань сесії нового Primary можуть виконувати записи;
- PostgreSQL формує нову timeline;
- у поточному PGDATA зберігається новий стан, тому перезапуск сервера не має автоматично повернути його в Standby.

Не видаляємо standby.signal вручну та не редагуємо PGDATA для виконання promotion. PostgreSQL сам керує завершенням recovery. Навіть якщо первинні параметри primary_conninfo та primary_slot_name залишаються у конфігурації, вони використовуються саме у режимі Standby; на новому Primary вони не відновлюють старий WAL streaming.

### 2.3. Timeline і ризик повернення старого Primary

Timeline позначає окрему гілку історії WAL. При promotion створюється нова timeline, яка продовжує історію до точки завершення recovery і далі розвивається незалежно.

![Історія WAL перед promotion і після нього](diagrams/timeline-fork.svg)

[Відкрити схему окремо](diagrams/timeline-fork.svg)

System identifier фізичного кластера залишається тим самим, але timeline змінюється. Старий Primary може мати на попередній timeline WAL, якого не отримав Standby до відмови. Новий Primary розвиває свою гілку історії.

WAL із різних гілок не можна просто об'єднати. Якщо старий Primary запустити як незалежний сервер, він може прийняти записи, які не потраплять до нового Primary. Це ризик split-brain.

Асинхронна реплікація не гарантує RPO=0. Навіть якщо всі відомі тестові транзакції збереглися, це не доводить, що останній локально зафіксований WAL старого Primary повністю потрапив на Standby.

### 2.4. Мережева адреса після переключення

У Part 05 ми створили Service з selector:

~~~yaml
selector:
  app: postgres-stateful
  postgres-role: primary
~~~

Після promotion позначимо postgres-1 як primary. Kubernetes змінить backend Service, але не змінить DNS-ім'я та ClusterIP. Клієнт має встановити нове TCP-з'єднання; наявний сеанс не переноситься між PostgreSQL-серверами.

Важливий порядок: спочатку fencing, потім promotion, потім мітка primary. Зміна мітки сама по собі не виконує жодних операцій у PostgreSQL.

## 3. Перевірка вихідного стану

Працюємо з кореня репозиторію, в Bash на хості kind-кластера. Передумова: завершено Part 06, старий worker зупинено, primary-мітку зі старого Pod прибрано, а postgres-1 перебуває у recovery.

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl config current-context
kind get nodes --name pg-ha-lab
kubectl get nodes
kubectl get sts,pods,pvc,svc -n postgres-lab -o wide
kubectl get pods -n postgres-lab -l app=postgres-stateful -L postgres-role -o wide
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o wide
~~~

| Компонент | Необхідний стан |
|---|---|
| postgres-0 | Недоступний; worker зупинено у Part 06 |
| postgres-1 | Ready, Hot Standby, мітка postgres-role=standby |
| postgres-primary | Існує; немає готових backend |
| postgres-client | Працює на доступному worker |
| StatefulSet postgres | Бажана кількість 2; не змінюємо її |
| PVC | Обидва claim збережено |

Якщо Part 06 завершено через процедуру скасування експерименту і старий Primary знову працює, не переходьте до promotion — спочатку повторіть моделювання відмови.

## 4. Крок 1. Перевіряємо fencing старого Primary

### 4.1. Визначаємо імена worker

Візьміть зафіксовані у Part 06 імена. Якщо термінал було закрито, визначимо worker, на якому працює postgres-1, і другий worker (наш кластер має рівно два worker):

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
CANDIDATE_NODE=$(kubectl get pod postgres-1 -n postgres-lab -o jsonpath='{.spec.nodeName}')
OLD_PRIMARY_NODE=
case "$CANDIDATE_NODE" in
    pg-ha-lab-worker) OLD_PRIMARY_NODE=pg-ha-lab-worker2 ;;
    pg-ha-lab-worker2) OLD_PRIMARY_NODE=pg-ha-lab-worker ;;
    *) echo "Unexpected candidate node; STOP" ;;
esac
printf 'Candidate worker: %s\nOld Primary worker: %s\n' "$CANDIDATE_NODE" "$OLD_PRIMARY_NODE"
~~~

Зіставте OLD_PRIMARY_NODE з вашими нотатками Part 06. Якщо старий Pod ще існує, перевірте також його nodeName:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pod postgres-0 -n postgres-lab -o wide
~~~

Pod може залишатися Running на рівні API або бути Terminating. Саме тому орієнтуємося на стан Docker, а не на один статус Pod.

### 4.2. Перевіряємо Docker та вимикаємо автоматичний рестарт

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
docker context show
docker inspect --format '{{.Name}} cluster={{index .Config.Labels "io.x-k8s.kind.cluster"}} running={{.State.Running}} status={{.State.Status}} restart={{.HostConfig.RestartPolicy.Name}}' "$OLD_PRIMARY_NODE" "$CANDIDATE_NODE"
~~~

Перевірте, що обидва контейнери належать pg-ha-lab, старий worker має running=false / exited, а worker кандидата — running=true. Не продовжуйте при будь-якій невідповідності.

Щоб Docker не перезапустив старий контейнер автоматично, наприклад після рестарту Docker daemon, встановимо restart policy no **тільки для вже зупиненого** worker лабораторії:

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
(
    set -e
    test "$(kubectl config current-context)" = kind-pg-ha-lab
    test -n "$OLD_PRIMARY_NODE"
    test "$OLD_PRIMARY_NODE" != "$CANDIDATE_NODE"
    test "$(docker inspect --format '{{index .Config.Labels "io.x-k8s.kind.cluster"}}' "$OLD_PRIMARY_NODE")" = pg-ha-lab
    test "$(docker inspect --format '{{.State.Status}}' "$OLD_PRIMARY_NODE")" = exited
    test "$(docker inspect --format '{{.State.Running}}' "$CANDIDATE_NODE")" = true
    docker update --restart=no "$OLD_PRIMARY_NODE"
)
~~~

Якщо блок повернув помилку, зупиніться. Знову виконайте docker inspect з попереднього пункту та переконайтеся, що restart=no, running=false для OLD_PRIMARY_NODE.

Це додаткове ручне блокування в нашій лабораторії. Воно не захищає від навмисної команди docker start, тому до завершення failover ніхто не повинен запускати старий контейнер. У production потрібен надійний fencing-механізм, який враховує мережеві розділення та автоматичні рестарти.

Не видаляємо Docker-контейнер, Node чи PVC. Не застосовуємо force delete до postgres-0. Не змінюємо число реплік StatefulSet: масштабування з 2 до 1 видалить postgres-1 (ordinal 1), тобто кандидата для promotion.

### 4.3. Перевіряємо відсутність клієнтського backend

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pods -n postgres-lab -l app=postgres-stateful,postgres-role=primary
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o "custom-columns=NAME:.metadata.name,POD:.endpoints[*].targetRef.name,READY:.endpoints[*].conditions.ready"
kubectl exec -n postgres-lab postgres-client -- timeout 8s psql -X -w -c "SELECT 1;"
~~~

У нормальному вихідному стані перша команда поверне No resources found, у EndpointSlice не буде готових backend, новий SQL-сеанс не встановиться.

Якщо старий Pod усе ще має primary-мітку, після перевірки його fencing видаліть її:

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl label pod postgres-0 -n postgres-lab postgres-role-
~~~

Повторіть перевірку та дочекайтеся оновлення EndpointSlice. Видалення мітки не замінює fencing, воно лише прибирає backend клієнтського Service.

## 5. Крок 2. Перевіряємо готовність кандидата

На postgres-1:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-1 -- psql -X -U labadmin -d labdb
~~~

~~~sql
SELECT pg_is_in_recovery(),
       current_setting('transaction_read_only') AS read_only;

SELECT system_identifier FROM pg_control_system();

SELECT timeline_id, prev_timeline_id, checkpoint_lsn
FROM pg_control_checkpoint();

SELECT pg_last_wal_receive_lsn() AS received_lsn,
       pg_last_wal_replay_lsn() AS replayed_lsn,
       pg_get_wal_replay_pause_state() AS replay_state;

SELECT status, sender_host, slot_name
FROM pg_stat_wal_receiver;

SELECT id, message, created_at
FROM client_probe
ORDER BY id DESC LIMIT 5;
\q
~~~

Що потрібно перевірити перед promotion:

- recovery=true і read_only=on;
- існує контрольний рядок з відомим ID, записаний у Part 06;
- відтворення WAL не призупинене;
- кандидат відтворив доступні записи WAL, наскільки це можливо визначити за replay LSN;
- немає робочого WAL-з'єднання зі старим Primary (якщо воно ще відображається через timeout, дочекайтеся його розриву).

Збережіть system_identifier, timeline_id та replayed_lsn для порівняння після promotion. У початковому стенді timeline зазвичай дорівнює 1.

received_lsn та replayed_lsn — різні позиції. Якщо replay LSN ще просувається, зачекайте та повторіть запит. Не використовуйте їх точну рівність як єдину обов'язкову умову promotion: отриманий WAL може містити неповний останній запис. PostgreSQL при завершенні recovery сам відтворює доступний придатний WAL. Якщо replay вручну призупинено, з'ясуйте причину та відновіть його до продовження.

Пам'ятайте: ми не можемо отримати точну останню LSN недоступного старого Primary, тому не можемо гарантувати відсутність втрати всіх підтверджених транзакцій.

## 6. Крок 3. Promotion Standby

### 6.1. SQL-команда pg_promote

Використаємо SQL-функцію pg_promote(wait, wait_seconds). Перший аргумент true означає очікування завершення операції, другий — максимальний час очікування в секундах.

~~~sql
SELECT pg_promote(true, 60);
~~~

Цю функцію виконуємо **безпосередньо на postgres-1**, оскільки клієнтський Service поки не має backend. Роль labadmin у нашому стенді має достатні привілеї для promotion.

Перед самим виконанням повторно перевіримо fencing та стан кандидата. Блок нижче перерветься при помилці будь-якої перевірки.

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
(
    set -e
    test "$(kubectl config current-context)" = kind-pg-ha-lab
    test "$OLD_PRIMARY_NODE" != "$CANDIDATE_NODE"
    test "$(docker inspect --format '{{index .Config.Labels "io.x-k8s.kind.cluster"}}' "$OLD_PRIMARY_NODE")" = pg-ha-lab
    test "$(docker inspect --format '{{.State.Status}}' "$OLD_PRIMARY_NODE")" = exited
    test "$(docker inspect --format '{{.HostConfig.RestartPolicy.Name}}' "$OLD_PRIMARY_NODE")" = no
    test "$(docker inspect --format '{{.State.Running}}' "$CANDIDATE_NODE")" = true
    test "$(kubectl get pod postgres-1 -n postgres-lab -o jsonpath='{.spec.nodeName}')" = "$CANDIDATE_NODE"
    primary_pods=$(kubectl get pods -n postgres-lab -l app=postgres-stateful,postgres-role=primary -o name)
    test -z "$primary_pods"
    recovery=$(kubectl exec -n postgres-lab postgres-1 -- psql -X -w -v ON_ERROR_STOP=1 -At -U labadmin -d labdb -c "SELECT pg_is_in_recovery();")
    test "$recovery" = t
    kubectl exec -n postgres-lab postgres-1 -- psql -X -w -v ON_ERROR_STOP=1 -U labadmin -d labdb -c "SELECT pg_promote(true, 60);"
)
~~~

Очікуємо:

~~~text
 pg_promote
------------
 t
(1 row)
~~~

Якщо функція повернула false, це означає, що завершення promotion не підтверджене в межах часу очікування. Не перенаправляйте трафік і не виконуйте promotion повторно навмання: перевірте pg_is_in_recovery() та логи. SQL-з'єднання або kubectl exec можуть також перерватися, хоча сервер продовжить операцію.

Альтернатива pg_promote() — pg_ctl promote, запущений від системного користувача postgres з правильним PGDATA. Для заняття використовуємо один метод, не обидва.

### 6.2. Перевіряємо реальну роль нового Primary

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-1 -- psql -X -w -U labadmin -d labdb -c "SELECT pg_is_in_recovery(), current_setting('transaction_read_only');"
kubectl logs postgres-1 -n postgres-lab --tail=80
~~~

Очікуємо recovery=f та read_only=off. У логах шукаємо повідомлення про отримання запиту promotion, завершення recovery і вибір нової timeline. Точне формулювання повідомлень залежить від версії PostgreSQL.

Лише після успішного підтвердження ролі переходьте далі. Pod і PVC залишаються тими самими, не потрібно пересоздавати Pod чи StatefulSet.

## 7. Крок 4. Досліджуємо нову timeline

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-1 -- psql -X -U labadmin -d labdb
~~~

~~~sql
SELECT system_identifier FROM pg_control_system();

CHECKPOINT;

SELECT timeline_id, prev_timeline_id, checkpoint_lsn
FROM pg_control_checkpoint();

SELECT pg_current_wal_lsn() AS current_lsn,
       pg_walfile_name(pg_current_wal_lsn()) AS wal_file;

SELECT status, sender_host
FROM pg_stat_wal_receiver;

SELECT application_name, state
FROM pg_stat_replication;

SELECT slot_name, slot_type, active
FROM pg_replication_slots;
\q
~~~

CHECKPOINT тут виконуємо для навчальної демонстрації актуальних checkpoint-метаданих. Це не вимога для самого promotion і не механізм запобігання втраті WAL старого Primary.

Очікуваний результат:

| Показник | До promotion | Після promotion |
|---|---|---|
| system_identifier | Ідентифікатор фізичного кластера | Той самий |
| pg_is_in_recovery() | t | f |
| timeline_id | Наприклад 1 | Нова, наприклад 2 |
| pg_stat_wal_receiver | Неактивний або останній стан отримання WAL | 0 рядків |
| pg_stat_replication | 0 рядків у нашій топології | 0 рядків, новий Standby ще не налаштований |
| pg_replication_slots | Очікуємо відсутність фізичного слота старого Primary | Не створюється автоматично слот для старого Primary |

Перші вісім шістнадцяткових символів імені WAL-файла представляють timeline. Наприклад, на timeline 2 ім'я сегмента починається з 00000002. Конкретне значення може відрізнятися; не потрібно очікувати саме timeline 2 у повторно використаному кластері.

Фізичний слот postgres_1 був створений на старому Primary для старого напрямку реплікації. Він не є автоматично синхронізованим механізмом для зворотного напрямку після failover.

Тепер postgres-1 — єдиний доступний Primary. Реплікація на інший сервер відсутня. Сервіс буде відновлено, але резервування ще не відновлено.

## 8. Крок 5. Перенаправляємо Service на новий Primary

Promotion змінює роль PostgreSQL, але не метадані Kubernetes. Система все ще не знає, що postgres-1 потрібно додати до postgres-primary. Переконайтеся, що Service не має backend і старий worker залишається зупиненим.

Зафіксуйте ClusterIP та UID Service:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get svc postgres-primary -n postgres-lab -o "custom-columns=NAME:.metadata.name,UID:.metadata.uid,IP:.spec.clusterIP"
kubectl get pods -n postgres-lab -l app=postgres-stateful,postgres-role=primary
~~~

Змінимо мітку лише після SQL-перевірки реальної ролі кандидата і повторної перевірки Docker:

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
(
    set -e
    test "$(kubectl config current-context)" = kind-pg-ha-lab
    test "$(docker inspect --format '{{.State.Status}}' "$OLD_PRIMARY_NODE")" = exited
    test "$(docker inspect --format '{{.HostConfig.RestartPolicy.Name}}' "$OLD_PRIMARY_NODE")" = no
    test "$(kubectl get pod postgres-1 -n postgres-lab -o jsonpath='{.spec.nodeName}')" = "$CANDIDATE_NODE"
    primary_pods=$(kubectl get pods -n postgres-lab -l app=postgres-stateful,postgres-role=primary -o name)
    test -z "$primary_pods"
    writable=$(kubectl exec -n postgres-lab postgres-1 -- psql -X -w -v ON_ERROR_STOP=1 -At -U labadmin -d labdb -c "SELECT NOT pg_is_in_recovery() AND current_setting('transaction_read_only') = 'off';")
    test "$writable" = t
    kubectl label pod postgres-1 -n postgres-lab postgres-role=primary --overwrite
)
~~~

У разі помилки зупиніться і перевірте попередні кроки.

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pods -n postgres-lab -l app=postgres-stateful -L postgres-role -o wide
kubectl get pods -n postgres-lab -l app=postgres-stateful,postgres-role=primary
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o "custom-columns=NAME:.metadata.name,POD:.endpoints[*].targetRef.name,IP:.endpoints[*].addresses[*],READY:.endpoints[*].conditions.ready"
kubectl get svc postgres-primary -n postgres-lab -o "custom-columns=NAME:.metadata.name,UID:.metadata.uid,IP:.spec.clusterIP"
~~~

Дочекайтеся оновлення EndpointSlice. Очікуємо:

~~~text
NAME                     POD          IP           READY
postgres-primary-xxxxx   postgres-1   10.244.x.y   true
~~~

IP має збігатися з адресою postgres-1. UID і ClusterIP Service не змінилися; ми не видаляли й не створювали новий Service. Не потрібно вручну змінювати EndpointSlice, Service selector або PGHOST клієнта.

## 9. Крок 6. Перевіряємо відновлення доступу клієнта

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-client -- getent hosts postgres-primary
kubectl exec -n postgres-lab postgres-client -- timeout 8s psql -X -w -c "SELECT inet_server_addr() AS backend_ip, inet_server_port() AS backend_port, pg_is_in_recovery(), current_setting('transaction_read_only') AS read_only;"
~~~

Очікуємо IP postgres-1, порт 5432, recovery=false, read_only=off.

Повторіть запит кілька разів, якщо EndpointSlice вже оновився, а мережевий dataplane ще не застосував зміни. Підключення не має потрапляти на старий Primary.

До Part 06 клієнт отримував адресу postgres-0 у inet_server_addr(). Під час відмови нові з'єднання не працювали. Після promotion та оновлення мітки ті самі параметри клієнта ведуть на postgres-1.

На цьому етапі лише фіксуємо відновлення з'єднання і роль сервера. У Part 08 виконаємо запис через Service, перевіримо контрольну транзакцію та поведінку клієнта при повторному підключенні. Відновлення доступу ще не підтверджує збереження всіх даних.

## 10. Чого не можна робити після promotion

**Не виконуйте docker start старого worker за інструкцією скасування експерименту з Part 06.** Та інструкція придатна лише до promotion.

Старий Primary має власний PGDATA з попередньою timeline. Його штатний запуск може повернути старий сервер у режим Primary, навіть якщо client Service не містить його IP. Через інший Service або прямий доступ він може приймати записи. Cordon не зупиняє вже існуючі Pod і не є fencing.

Для відновлення резервування потрібно підготувати старий Primary як новий Standby:

- гарантувати відсутність старого writable сервера;
- за потреби зберегти його старий PGDATA для аналізу можливих втрачених транзакцій;
- виконати новий pg_basebackup з нового Primary або pg_rewind, якщо виконані його передумови та доступний потрібний WAL;
- налаштувати підключення до нового Primary, а за потреби створити новий слот;
- запустити підготовлений Standby та перевірити streaming.

Це окрема процедура rejoin. Не виконуємо її в Part 07, не замінюємо PGDATA старого сервера і не стираємо його PVC. Залишаємо worker у стані exited із restart=no. Якщо він випадково запустився, негайно припиніть лабораторні записи і відновіть блокування старого Primary; не намагайтеся об'єднати розбіжні історії простим копіюванням WAL.

## 11. Діагностика

| Симптом | Що перевірити |
|---|---|
| Guard перед pg_promote завершився помилкою | Docker context, стан worker, restart policy, імена, мітки, recovery кандидата |
| pg_promote повернув false або з'єднання перерване | Логи, pg_is_in_recovery(); не вважати promotion автоматично скасованим |
| recovery=true після запиту | Чи продовжується recovery та replay WAL; чи дійсно викликано promotion на postgres-1 |
| recovery=false, але read_only=on | Налаштування default_transaction_read_only, поточної сесії, ролі |
| PostgreSQL вже Primary, але Service без backend | Мітка postgres-role, Ready, EndpointSlice |
| Service веде на неправильний Pod | Перевірити реальні ролі, прибрати неправильні мітки; переконатися у fencing |
| Клієнт не підключається після появи endpoint | DNS, готовність Pod, мережева конвергенція; перевірити пряме підключення до нового Primary |
| Старий worker несподівано running | Небезпека двох Primary; припинити записи та знову заблокувати старий Primary |

## 12. Підсумок та перехід до Part 08

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
docker inspect --format '{{.Name}} running={{.State.Running}} restart={{.HostConfig.RestartPolicy.Name}}' "$OLD_PRIMARY_NODE" "$CANDIDATE_NODE"
kubectl get pods -n postgres-lab -L postgres-role -o wide
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o wide
kubectl exec -n postgres-lab postgres-client -- psql -X -w -c "SELECT inet_server_addr(), pg_is_in_recovery();"
~~~

| Компонент | Стан наприкінці Part 07 |
|---|---|
| Worker старого Primary | exited, restart=no, cordoned |
| postgres-0 | Не працює, старий PGDATA збережено |
| postgres-1 | Новий Primary, recovery=false, нова timeline |
| postgres-primary | Та сама ClusterIP, один готовий backend postgres-1 |
| postgres-client | Під'єднується до postgres-primary без зміни конфігурації |
| StatefulSet та PVC | Без змін |
| Реплікація до іншого вузла | Поки відсутня |

Збережіть результат запиту timeline_id, UID/ClusterIP Service, IP нового Primary та ID контрольного рядка з Part 06. Використаємо їх для Part 08.

У Part 08 перевіримо стан даних, можливість запису на новий Primary та поведінку клієнта після розриву й повторного підключення. У Part 09 додамо HA-автоматизацію. Поки що відновлено лише працездатність одного Primary, а не повноцінну відмовостійкість.

## 13. Контрольні запитання

1. Чим failover відрізняється від promotion і switchover?
2. Чому перед pg_promote потрібно гарантувати fencing?
3. Що робить pg_promote(true, 60) і що означає false?
4. Чому system_identifier залишається тим самим, а timeline змінюється?
5. Чому асинхронна реплікація не гарантує збереження останнього COMMIT?
6. Чому після promotion Kubernetes Service ще не направляє трафік до нового Primary?
7. Чому UID і ClusterIP Service залишаються незмінними?
8. Чому старий Primary не можна просто запустити після failover?
9. Чому відновлення доступу до Primary не означає відновлення резервування?

## 14. Документація

- [PostgreSQL 18 — Failover](https://www.postgresql.org/docs/18/warm-standby-failover.html)
- [PostgreSQL 18 — Recovery Control Functions (pg_promote)](https://www.postgresql.org/docs/18/functions-admin.html#FUNCTIONS-RECOVERY-CONTROL)
- [PostgreSQL 18 — Log-Shipping Standby Servers](https://www.postgresql.org/docs/18/warm-standby.html)
- [PostgreSQL 18 — System Information Functions](https://www.postgresql.org/docs/18/functions-info.html)
- [PostgreSQL 18 — pg_rewind](https://www.postgresql.org/docs/18/app-pgrewind.html)
- [Kubernetes — EndpointSlices](https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/)
- [Docker — docker container update](https://docs.docker.com/reference/cli/docker/container/update/)
