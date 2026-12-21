# Практична частина 08. Перевірка даних та поведінки клієнтів після failover

**Курс:** Адміністрування та захист баз даних  
**Середовище:** kind · Kubernetes · PostgreSQL 18.x  
**Попередній етап:** [Part 07 — ручний failover PostgreSQL](../part07/README.md)  
**Поточний етап:** 8 із 9 — перевірка результатів ручного переключення.

## 1. Мета заняття

Після Part 07 postgres-1 став новим Primary, а Service postgres-primary почав спрямовувати до нього нові TCP-з'єднання. Тепер необхідно довести, що перемикання дійсно відновило працездатність бази для клієнта.

Перевіримо окремо:

1. правильність маршрутизації та ролі нового Primary;
2. збереження відомих даних, які було записано до відмови;
3. успішне виконання нової транзакції через той самий Service;
4. можливість повторного підключення та відсутність перенесення стану старої сесії;
5. обмеження RPO, RTO та резервування після failover.

**Для живої лекції:** базові перевірки — розділи 3–7 та підсумок. Додаткові експерименти із сесією та повторним виконанням запису наведено окремо для самостійної роботи. Це дозволяє виконати основну частину приблизно за 5–7 хвилин на підготовленому стенді.

**Межі етапу:** не відновлюємо старий Primary як Standby, не запускаємо його worker, не виконуємо failback та не встановлюємо Patroni. У Part 09 перейдемо до автоматизації на окремому підготовленому стенді.

## 2. Теорія: три різні результати failover

![Доступність, збереження даних і резервування](diagrams/failover-validation.svg)

[Відкрити схему окремо](diagrams/failover-validation.svg)

Після відмови не можна вважати систему повністю відновленою лише тому, що клієнт отримав відповідь на SELECT 1.

| Властивість | Що перевіряємо |
|---|---|
| Доступність | Новий SQL-сеанс через postgres-primary встановлюється |
| Правильність ролі | Фактичний backend — postgres-1, recovery=false |
| Збереження даних | Відомі контрольні записи з попередньої timeline присутні і мають правильний вміст |
| Можливість запису | Новий COMMIT успішно виконується через клієнтський Service |
| Резервування | Чи існує робочий Standby нового Primary |

Ці перевірки відповідають на різні запитання. Зокрема, успішний COMMIT після promotion не доводить, що всі COMMIT старого Primary збережені. Доступний Primary без Standby також не означає, що відновлено відмовостійкість.

### 2.1. Що сталося з асинхронними транзакціями

До відмови Primary виконував локальний COMMIT та асинхронно передавав WAL. У разі аварії транзакції, WAL яких не встиг потрапити на Standby, можуть бути відсутніми на новому Primary.

В експерименті Part 06 ми спеціально дочекалися появи контрольного рядка на Standby **до зупинки worker**. Тому очікуємо знайти цей рядок після promotion. Це доказ збереження саме перевіреної транзакції, а не доказ RPO=0 для всієї бази.

### 2.2. З'єднання та транзакція після розриву

Kubernetes Service надає постійну клієнтську адресу та спрямовує нове TCP-з'єднання до придатного backend. Він не переносить PostgreSQL-сесію чи незавершену транзакцію між серверами і не повторює SQL-команди.

Після втрати з'єднання клієнту потрібно встановити нову сесію. Тимчасові таблиці, сесійні advisory locks, підготовлені запити на сервері та інші атрибути старої сесії не переходять до нової.

![Поведінка клієнта при розриві та повторному підключенні](diagrams/client-reconnect.svg)

[Відкрити схему окремо](diagrams/client-reconnect.svg)

Якщо зв'язок зник під час COMMIT, клієнт може не знати, чи транзакцію було зафіксовано. Сліпе повторення операції запису може створити дублікати. Повторне підключення та безпечне повторення бізнес-операцій — різні задачі.

## 3. Перевірка вихідного стану та fencing

Виконуємо команди з кореня репозиторію. Передумова: завершено [Part 07](../part07/README.md), старий worker залишається зупиненим і має restart policy no.

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl config current-context
kubectl get nodes
kubectl get sts,pods,pvc,svc -n postgres-lab -o wide
kubectl get pods -n postgres-lab -l app=postgres-stateful -L postgres-role -o wide
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o wide
~~~

Очікуємо:

- правильний контекст kind-pg-ha-lab;
- postgres-1 Ready з міткою postgres-role=primary;
- postgres-primary має один готовий backend postgres-1;
- postgres-client доступний;
- StatefulSet має бажану кількість Pod 2, але старий екземпляр недоступний.

Перевіримо фактичний стан обох worker. Команди наведено для Bash. Імена з Part 07 можна використати повторно або відновити за поточним розміщенням postgres-1:

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
CANDIDATE_NODE=$(kubectl get pod postgres-1 -n postgres-lab -o jsonpath='{.spec.nodeName}')
OLD_PRIMARY_NODE=
case "$CANDIDATE_NODE" in
    pg-ha-lab-worker) OLD_PRIMARY_NODE=pg-ha-lab-worker2 ;;
    pg-ha-lab-worker2) OLD_PRIMARY_NODE=pg-ha-lab-worker ;;
    *) echo "Unexpected node; STOP" ;;
esac
printf 'New Primary worker: %s\nOld Primary worker: %s\n' "$CANDIDATE_NODE" "$OLD_PRIMARY_NODE"
docker inspect --format '{{.Name}} cluster={{index .Config.Labels "io.x-k8s.kind.cluster"}} running={{.State.Running}} status={{.State.Status}} restart={{.HostConfig.RestartPolicy.Name}}' "$OLD_PRIMARY_NODE" "$CANDIDATE_NODE"
~~~

Продовжуйте лише після перевірки, що контейнери належать pg-ha-lab, старий worker має running=false, status=exited, restart=no, новий — running=true. Якщо старий worker несподівано працює, зупиніть усі лабораторні записи й встановіть причину. Не виконуйте новий promotion.

**Не запускаємо старий Primary**, щоб порівняти таблиці. Це створює ризик split-brain. Старий PVC залишається недоторканим.

## 4. Крок 1. Перевірка незмінності клієнтської адреси

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get svc postgres-primary -n postgres-lab -o "custom-columns=NAME:.metadata.name,UID:.metadata.uid,IP:.spec.clusterIP"
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o "custom-columns=POD:.endpoints[*].targetRef.name,IP:.endpoints[*].addresses[*],READY:.endpoints[*].conditions.ready"
kubectl get pod postgres-1 -n postgres-lab -o wide
kubectl exec -n postgres-lab postgres-client -- getent hosts postgres-primary
~~~

Порівняйте UID та ClusterIP з даними Part 07 до зміни мітки. DNS клієнтського Service також залишився незмінним. Змінився лише backend.

Тепер перевіримо фактичний сервер, до якого потрапляє нове з'єднання:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-client -- psql -X -w -v ON_ERROR_STOP=1 -c "SELECT inet_server_addr() AS backend_ip, inet_server_port() AS backend_port, pg_is_in_recovery(), current_setting('transaction_read_only') AS read_only;"
~~~

| Перевірка | До відмови | Після failover |
|---|---|---|
| PGHOST | postgres-primary | postgres-primary |
| ClusterIP / UID Service | Виділені у Part 05 | Ті самі |
| Фактичний backend | postgres-0 | postgres-1 |
| pg_is_in_recovery() | f | f |
| transaction_read_only | off | off |

Якщо backend IP не відповідає postgres-1, або recovery=true, не виконуйте записи: перевірте selector та роль PostgreSQL.

## 5. Крок 2. Перевірка даних до відмови

Перевіримо три групи даних, які створювали в попередніх частинах.

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-client -- psql -X -w -v ON_ERROR_STOP=1
~~~

~~~sql
-- Дані первинної фізичної копії з Part 03–04.
SELECT id, message FROM stateful_probe ORDER BY id;

-- WAL-зміни, виконані після налаштування streaming у Part 04.
SELECT id, message, created_at
FROM replication_probe ORDER BY id;

-- Записи, зроблені через клієнтський Service у Part 05–06.
SELECT id, message, created_at
FROM client_probe ORDER BY id;
~~~

Очікуємо побачити:

- у stateful_probe рядок data from postgres-0, а не старі незалежні дані postgres-1;
- у replication_probe запис streaming replication is working;
- у client_probe запис write through postgres-primary Service та контрольний рядок part06-before-failure.

Окремо знайдемо контрольну транзакцію Part 06:

~~~sql
SELECT id, message, created_at
FROM client_probe
WHERE message = 'part06-before-failure'
ORDER BY id;
~~~

Порівняйте конкретний id, message та created_at із результатом INSERT RETURNING і виводом Standby перед зупинкою worker. Не ототожнюйте наявність будь-якого рядка з таким текстом із збереженням саме останнього контрольного запису: при повторенні лабораторної роботи їх може бути кілька.

Висновок: якщо запис з тим самим ID і вмістом присутній, перевірена транзакція збереглася. Якщо інші тестові таблиці не створювалися в попередніх частинах, їх відсутність не є доказом втрати даних; перевіряйте тільки те, що справді було виконано і зафіксовано.

## 6. Крок 3. Нова транзакція на новому Primary

У тій самій сесії, яка підключена через postgres-primary:

~~~sql
BEGIN;

INSERT INTO client_probe(message)
VALUES ('part08-after-failover')
RETURNING id, message, created_at;

COMMIT;

SELECT pg_current_wal_lsn() AS after_failover_lsn;

\q
~~~

Запишіть новий ID. Зверніть увагу: результат INSERT RETURNING отримано ще до COMMIT, тому для підтвердження транзакції необхідно, щоб COMMIT завершився успішно.

У новому клієнтському сеансі (окремий процес psql) перевіримо видимість зафіксованих даних:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-client -- psql -X -w -v ON_ERROR_STOP=1 -c "SELECT id,message,created_at FROM client_probe WHERE message IN ('part06-before-failure','part08-after-failover') ORDER BY id;"
~~~

Очікуємо і контрольний рядок до відмови, і новий рядок після failover. Перевірте ID та вміст обох.

Для незалежної мережевої перевірки підключимося безпосередньо до нового Primary, використовуючи його DNS-ім'я в Headless Service:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-client -- psql -X -w -h postgres-1.postgres-headless -c "SELECT id,message,created_at FROM client_probe WHERE message='part08-after-failover' ORDER BY id;"
~~~

Новий запис має бути на тому самому PostgreSQL. Це не друга копія даних: ми звернулися до одного сервера двома мережевими шляхами.

### Результат основного експерименту

| Дія | До відмови | Під час відмови | Після failover |
|---|---|---|---|
| DNS postgres-primary | Працює | Працює, якщо CoreDNS доступний | Працює |
| Нове з'єднання через Service | Підключено до postgres-0 | Не встановлюється | Підключено до postgres-1 |
| SELECT через Service | Так | Ні | Так |
| INSERT + COMMIT через Service | Так | Ні | Так |
| Відомий контрольний запис | На Primary та Standby перед відмовою | Доступний безпосередньо на Standby | Присутній на новому Primary |

Відновлення запису доведено реальним COMMIT, а не лише станом Ready або значенням pg_is_in_recovery().

## 7. Крок 4. Статус резервування та оцінка відновлення

### 7.1. Перевіряємо, чи відновлено реплікацію

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-1 -- psql -X -w -U labadmin -d labdb -c "SELECT system_identifier FROM pg_control_system();"
kubectl exec -n postgres-lab postgres-1 -- psql -X -w -U labadmin -d labdb -c "SELECT timeline_id,prev_timeline_id FROM pg_control_checkpoint();"
kubectl exec -n postgres-lab postgres-1 -- psql -X -w -U labadmin -d labdb -c "SELECT application_name,state,sync_state FROM pg_stat_replication;"
kubectl get statefulset postgres -n postgres-lab
~~~

Очікуємо той самий system_identifier фізичного кластера та нову timeline. У pg_stat_replication має бути 0 рядків: нового Standby ще немає. Старий worker залишається зупиненим.

Система відновила клієнтський доступ, але працює в деградованому стані. Якщо тепер відмовить postgres-1 або його локальний том, немає іншого синхронізованого сервера для наступного failover. Сам факт існування StatefulSet із replicas=2 не змінює цього.

### 7.2. Оцінка втрати даних та часу відновлення

Студенти вже знайомі з визначеннями RPO та RTO. Тут застосуємо їх до отриманих результатів.

| Показник | Що можемо встановити у цьому практикумі |
|---|---|
| Збереження контрольного запису | Порівняння ID та вмісту до відмови й після неї |
| Втрата відомих транзакцій | Кількість відсутніх записів із відомого набору успішно підтверджених транзакцій (лише для цього набору) |
| Фактична втрата даних усієї БД | Не доведено: недоступний старий Primary, немає повного незалежного журналу підтверджень COMMIT |
| Фактичний час відновлення запису | Час відмови до першого підтвердженого успішного COMMIT через Service |
| Відновлення резервування | Не відбулося; новий Standby відсутній |

Якщо у Part 06 зафіксували timestamp відмови, а зараз зафіксували час першого успішного запису, можна оцінити час відновлення сервісу. Наприклад, від 10:00:00 UTC до 10:02:30 UTC — приблизно 150 секунд до підтвердження запису. Це умовний приклад, а не результат нашого запуску.

Якщо успішність перевірялася лише періодичними SELECT, ми знаємо інтервал між останнім неуспішним та першим успішним запитом. Це оцінка доступності з'єднань, а не точний час відновлення запису. Якщо потрібні timestamp не записували, створювати їх заднім числом не потрібно.

Не використовуйте різницю числових ID identity як кількість втрачених транзакцій: sequence може мати пропуски через rollback, кешування та інші причини. Не порівнюйте механічно LSN старої та нової timeline для оцінки втрати транзакцій. Потрібно враховувати історію WAL та фактичні підтвердження клієнтів.

RTO і RPO як вимоги бізнесу не визначаються одним успішним запуском лабораторії. Зафіксовані спостереження дають лише результати конкретного сценарію.

## 8. Додатковий експеримент A. Сесія та повторне підключення

Цей експеримент можна виконати після основних перевірок. Він **не повторює відмову worker та не виконує новий failover**. Імітуємо втрату однієї конкретної сесії на новому Primary, щоб показати, що повторне підключення створює нову сесію, а старий сесійний стан не відновлюється.

### 8.1. Відкрийте термінал A

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-client -- psql -X -w
~~~

~~~sql
SET application_name = 'part08-session-demo';

SELECT pg_backend_pid() AS session_pid, inet_server_addr();

CREATE TEMP TABLE part08_session_probe (note text);
INSERT INTO part08_session_probe VALUES ('session-local state');
SELECT * FROM part08_session_probe;
~~~

Збережіть session_pid. Не закривайте термінал A. Тут немає незавершеної користувацької транзакції: psql за замовчуванням працює в autocommit.

### 8.2. Відкрийте термінал B

Відкриваємо окремий сеанс адміністратора безпосередньо на postgres-1:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-1 -- psql -X -U labadmin -d labdb
~~~

~~~sql
SELECT pid, usename, application_name, client_addr, state
FROM pg_stat_activity
WHERE application_name = 'part08-session-demo';
~~~

Переконайтеся, що знайдено саме сеанс з термінала A. Запит psql нижче запропонує ввести записаний PID. Не використовуйте PID іншого клієнта.

~~~sql
\prompt 'PID тестової сесії з термінала A: ' demo_pid

SELECT pg_terminate_backend(pid)
FROM pg_stat_activity
WHERE pid = :'demo_pid'::integer
  AND pid <> pg_backend_pid()
  AND backend_type = 'client backend'
  AND usename = 'labadmin'
  AND application_name = 'part08-session-demo';

\q
~~~

Очікуємо один рядок зі значенням t (сигнал завершення надіслано). Якщо сеанс ще не завершився, зачекайте кілька секунд. Якщо рядків немає, перевірте PID і мітку сесії, не завершуйте всі процеси PostgreSQL.

### 8.3. Поверніться до термінала A

~~~sql
SELECT pg_backend_pid(), inet_server_addr();
~~~

Очікуємо повідомлення про завершення або втрату з'єднання. Інтерактивний psql може автоматично спробувати повторне підключення. Якщо він повернувся до робочого prompt, виконайте наступну команду; якщо ні — вийдіть і повторно запустіть клієнтську команду з пункту 8.1. У новій сесії не створюйте тимчасову таблицю ще раз.

~~~sql
SELECT pg_backend_pid(), inet_server_addr(),
       to_regclass('pg_temp.part08_session_probe') AS old_temp_table;

SELECT id, message
FROM client_probe
WHERE message = 'part08-after-failover'
ORDER BY id;

\q
~~~

У новій сесії PID зазвичай інший, old_temp_table дорівнює NULL, а постійні зафіксовані дані доступні. Це підтверджує відсутність перенесення сесійного стану. При справжньому failover старий сервер також може бути недоступний, і клієнту доведеться створити нове TCP-з'єднання через Service.

Не екстраполюйте час цього штучного розриву сесії на RTO відмови worker.

## 9. Додатковий експеримент B. Невизначений результат COMMIT та ідемпотентність

У реальній системі можливі три ситуації після втрати зв'язку:

- транзакцію не зафіксовано;
- транзакцію зафіксовано, але клієнт не отримав підтвердження;
- транзакцію підтверджено на старому Primary, але її WAL не збереглося на новому Primary при асинхронному failover.

У нашому експерименті не створюємо нову аварію. Моделюємо повторне надсилання вже виконаної операції після втрати інформації про її результат. Це ілюстрація механізму, а не експериментальне перехоплення відповіді COMMIT.

Кожній логічній операції присвоїмо стабільний request_id. Повтор того самого запиту використовує той самий ідентифікатор.

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-client -- psql -X -w -v ON_ERROR_STOP=1
~~~

~~~sql
CREATE TABLE IF NOT EXISTS client_operation (
    request_id text PRIMARY KEY,
    payload text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

BEGIN;
INSERT INTO client_operation(request_id, payload)
VALUES ('part08-operation-001', 'create demo order')
ON CONFLICT (request_id) DO NOTHING
RETURNING request_id, payload, created_at;
COMMIT;
\q
~~~

На першому виконанні створено один рядок. Повторимо логічно ту саму операцію в іншій клієнтській сесії, ніби після відновлення з'єднання:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-client -- psql -X -w -v ON_ERROR_STOP=1
~~~

~~~sql
BEGIN;
INSERT INTO client_operation(request_id, payload)
VALUES ('part08-operation-001', 'create demo order')
ON CONFLICT (request_id) DO NOTHING
RETURNING request_id, payload, created_at;

SELECT request_id, payload, created_at
FROM client_operation
WHERE request_id = 'part08-operation-001';
COMMIT;

SELECT count(*)
FROM client_operation
WHERE request_id = 'part08-operation-001';
\q
~~~

Очікуємо, що другий INSERT не створить нового рядка (INSERT 0 0), SELECT поверне вже наявну операцію, а count=1.

У реальному застосунку потрібно перевірити, що повторний request_id має саме той самий зміст запиту; інший payload з тим самим ключем — конфлікт, а не успішний повтор. Ідентифікатор запиту та бізнес-ефект мають зберігатися в одній транзакції. Зовнішні ефекти, наприклад платіж або повідомлення, потребують власного механізму узгодження.

Цей приклад не гарантує exactly-once обробку при втраті асинхронно реплікованого ідемпотентного запису. Він лише показує, як у межах наявного узгодженого стану БД запобігти дублюванню тієї самої операції.

## 10. Діагностика

| Симптом | Що перевірити |
|---|---|
| Service доступний, але recovery=true | Неправильний backend або promotion не завершено |
| Нове підключення працює, а попередня сесія не працює | Це очікувана поведінка після розриву TCP; клієнт має перепідключитися |
| Контрольний рядок відсутній | Конкретний ID, дані Part 06, фактичний backend, історію WAL; не створювати його повторно, доки не встановлено причину |
| INSERT не вдається на новому Primary | transaction_read_only, права ролі, SQL-помилку, правильність backend |
| У pg_stat_replication немає рядків | Для нашого стану після failover це очікувано; резервування ще не відновлено |
| Старий worker працює | Небезпека split-brain; припинити записи й відновити fencing |

## 11. Підсумок та перехід до Part 09

Перевірте кінцевий стан:

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
docker inspect --format '{{.Name}} running={{.State.Running}} restart={{.HostConfig.RestartPolicy.Name}}' "$OLD_PRIMARY_NODE" "$CANDIDATE_NODE"
kubectl get pods -n postgres-lab -L postgres-role -o wide
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o wide
kubectl exec -n postgres-lab postgres-client -- psql -X -w -c "SELECT inet_server_addr(), pg_is_in_recovery();"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT application_name,state FROM pg_stat_replication;"
~~~

Залишаємо:

- старий worker — exited, restart=no, cordoned;
- postgres-0 — не працює, його PVC збережено;
- postgres-1 — новий Primary, recovery=false;
- postgres-primary — незмінний Service із backend postgres-1;
- контрольний запис Part 06 та новий зафіксований запис Part 08;
- відсутній робочий Standby нового Primary.

**Не запускайте старий worker і не використовуйте інструкцію скасування з Part 06.** Вона була придатною виключно до promotion. Не видаляйте дані під час перевірок. Для rejoin необхідно окремо підготувати старий PGDATA як Standby нового Primary (див. Part 07).

### Які дії ми навчилися виконувати вручну

| Задача | Частина |
|---|---|
| Надати stateful-екземпляру стабільні ідентичність та сховище | Part 03 |
| Ініціалізувати Standby і запустити WAL streaming | Part 04 |
| Направити клієнтів до Primary | Part 05 |
| Виявити відмову і зафіксувати недоступність старого Primary | Part 06 |
| Перевірити fencing, виконати promotion та змінити маршрутизацію | Part 07 |
| Перевірити транзакції, повторне підключення та деградований стан | Part 08 |

Тепер зрозуміло, які ручні рішення повинен автоматизувати HA-рівень: координація ролей, вибір кандидата, promotion та підтримання узгодженого клієнтського доступу. У Part 09 розглянемо Patroni з механізмом координації через DCS. Для демонстрації автоматизації використаємо чистий, окремий kind-стенд, щоб не змішувати ручну топологію після failover зі станом Patroni.

## 12. Контрольні запитання

1. Чому SELECT 1 недостатньо для перевірки результатів failover?
2. Що саме доводить наявність контрольного рядка з Part 06?
3. Чим успішний INSERT RETURNING відрізняється від успішного COMMIT?
4. Чому те саме DNS-ім'я Service не означає збереження TCP-сесії?
5. Чому після розриву під час COMMIT не можна сліпо повторювати запис?
6. Чому identity ID не є надійним лічильником втрачених транзакцій?
7. Чим фактичний час успішного тестового підключення відрізняється від RTO?
8. Чому новий Primary без Standby є деградованим станом?
9. Які ручні дії має автоматизувати HA-рівень?

## 13. Документація

- [PostgreSQL 18 — Failover](https://www.postgresql.org/docs/18/warm-standby-failover.html)
- [PostgreSQL 18 — Log-Shipping Standby Servers](https://www.postgresql.org/docs/18/warm-standby.html)
- [PostgreSQL 18 — Database Connection Control Functions](https://www.postgresql.org/docs/18/libpq-connect.html)
- [PostgreSQL 18 — INSERT та ON CONFLICT](https://www.postgresql.org/docs/18/sql-insert.html)
- [PostgreSQL 18 — System Administration Functions](https://www.postgresql.org/docs/18/functions-admin.html)
- [Kubernetes — Service](https://kubernetes.io/docs/concepts/services-networking/service/)
