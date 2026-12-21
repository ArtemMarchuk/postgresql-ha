# Практична частина 04. Фізична потокова реплікація PostgreSQL

**Курс:** Адміністрування та захист баз даних  
**Середовище:** kind · Kubernetes · PostgreSQL 18.x  
**Попередній етап:** [Part 03 — StatefulSet та постійне сховище](../part03/README.md)  
**Поточний етап:** 4 із 9 — ручне налаштування фізичної реплікації.

## 1. Мета заняття

У попередній частині StatefulSet створив два незалежні сервери PostgreSQL. Кожен має власний PGDATA, але дані між ними не передаються.

Тепер збережемо postgres-0 як джерело даних (Primary), а postgres-1 перетворимо на Hot Standby. Для цього налаштуємо доступ до протоколу реплікації, створимо фізичну базову копію Primary і запустимо безперервне отримання та відтворення WAL на Standby.

Після виконання роботи студент зможе:

- пояснити роль фізичної базової копії, WAL, WAL sender і WAL receiver;
- створити обліковий запис із правом REPLICATION та дозволити реплікаційне підключення;
- підготувати PGDATA Standby за допомогою pg_basebackup;
- перевірити ролі серверів, стан реплікації та позиції WAL;
- довести, що Standby отримує зміни Primary і не приймає звичайні операції запису.

**Межі етапу:** доступ до поточного Primary через окремий Service, моделювання відмови, promotion і Patroni ще не налаштовуємо.

## 2. Теорія

### 2.1. Чому недостатньо двох PostgreSQL-екземплярів

У Part 03 обидва Pod були створені з однакового образу, але кожен виконав власну ініціалізацію initdb. Вони мають різні system_identifier та незалежні журнали WAL. Навіть однакові таблиці не роблять їх частинами одного реплікаційного кластера.

Фізична реплікація потребує спільного початкового фізичного стану. Саме тому не можна просто додати primary_conninfo до незалежного PGDATA postgres-1. Спочатку потрібна базова копія Primary.

![Архітектура фізичної реплікації](diagrams/streaming-replication.svg)

[Відкрити схему окремо](diagrams/streaming-replication.svg)

### 2.2. Базова копія і WAL

WAL (Write-Ahead Log) містить інформацію для відтворення змін фізичного стану PostgreSQL. Це не послідовність SQL-запитів.

Реплікація має дві фази:

1. **Ініціалізація:** утиліта pg_basebackup отримує фізичну копію файлового стану Primary та WAL, необхідний для узгодженого відновлення копії. Primary може продовжувати обслуговувати клієнтів.
2. **Поточна робота:** WAL receiver на Standby підключається до WAL sender на Primary. Отримані записи WAL зберігаються й відтворюються процесом відновлення Standby.

Через відтворення WAL передаються зміни таблиць, індексів, системних каталогів тощо. Реплікується фізичний кластер PostgreSQL, а не обрана таблиця або окрема база labdb. Потрібні сумісні версії та архітектура PostgreSQL; у стенді використовується ідентичний образ контейнера.

### 2.3. Hot Standby

Файл standby.signal у корені PGDATA вказує PostgreSQL, що він має працювати в режимі Standby. Параметр primary_conninfo описує підключення до джерела WAL, а primary_slot_name визначає слот реплікації.

За hot_standby=on після досягнення узгодженого стану сервер може обслуговувати запити читання, продовжуючи відтворення WAL. Звичайні операції запису в постійні таблиці у режимі recovery заборонені.

| Ознака | Primary | Hot Standby |
|---|---|---|
| pg_is_in_recovery() | false | true |
| SELECT | Так | Так, після досягнення узгодженого стану |
| INSERT / UPDATE / DELETE | Так | Ні |
| WAL streaming | WAL sender | WAL receiver |
| PGDATA | Власний PVC | Власний PVC із копією даних Primary |

### 2.4. Позиції WAL та асинхронна реплікація

LSN (Log Sequence Number) — позиція у потоці WAL, яку PostgreSQL використовує для відстеження прогресу.

![Позиції WAL](diagrams/wal-positions.svg)

| Позиція на Primary за pg_stat_replication | Значення |
|---|---|
| sent_lsn | До якої позиції WAL відправлено |
| write_lsn | До якої позиції Standby записав отриманий WAL |
| flush_lsn | До якої позиції Standby підтвердив стійке збереження WAL |
| replay_lsn | До якої позиції Standby відтворив WAL |

У роботі використаємо асинхронну реплікацію: synchronous_standby_names порожній. COMMIT у звичайному режимі довговічності очікує локального WAL flush на Primary, але не очікує підтвердження Standby. Тому після успішного COMMIT дані можуть з'явитися на Standby із затримкою. У разі втрати Primary частина підтверджених транзакцій потенційно може бути втрачена.

### 2.5. Фізичний replication slot

Фізичний слот допомагає Primary зберігати WAL, який ще потрібен конкретному споживачеві. Без слота тривале відставання може спричинити видалення потрібних WAL-сегментів, після чого Standby доведеться відновити з архіву або повторно ініціалізувати.

Створимо слот postgres_1. Встановимо max_slot_wal_keep_size=256MB, щоб покинутий слот у навчальному стенді не утримував необмежену кількість WAL. Це ліміт утримання WAL слотом у момент checkpoint, а не жорстка квота диска. Якщо слот втратить потрібний WAL, може знадобитися нова базова копія.

## 3. Вихідний стан

Працюємо з кореня репозиторію. Передумова: завершена [Part 03](../part03/README.md). Не створюємо новий кластер.

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl config current-context
kubectl get sts,pods,pvc,svc -n postgres-lab -o wide
kubectl get nodes -o wide
~~~

Очікуємо:

- контекст kind-pg-ha-lab;
- StatefulSet postgres з двома готовими Pod;
- PVC data-postgres-0 та data-postgres-1 у стані Bound;
- Headless Service postgres-headless;
- Deployment postgres-demo масштабований до нуля.

Перевіримо вихідний стан обох серверів:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-0 -- psql -U labadmin -d labdb -c "SELECT pg_is_in_recovery(), system_identifier FROM pg_control_system();"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT pg_is_in_recovery(), system_identifier FROM pg_control_system();"
~~~

Обидва мають повернути false, а system_identifier — відрізнятися. Якщо standby вже налаштований і system_identifier збігаються, **не повторюйте процедуру початкової ініціалізації**: переходьте до перевірок у розділі 8.

Усі подальші дії призначені лише для навчального стенда. Незалежні дані postgres-1 з Part 03 не об'єднуються з Primary: вони будуть відкладені в окремий каталог перед створенням базової копії. Не використовуйте цей сценарій для бази з цінними даними.

## 4. Крок 1. Налаштування Primary

### 4.1. Перевірка параметрів

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-0 -- psql -U labadmin -d labdb
~~~

~~~sql
SELECT name, setting, unit, context, pending_restart
FROM pg_settings
WHERE name IN (
    'wal_level', 'max_wal_senders', 'max_replication_slots',
    'hot_standby', 'listen_addresses', 'password_encryption',
    'synchronous_standby_names', 'max_slot_wal_keep_size'
)
ORDER BY name;
~~~

| Параметр | Необхідне значення для стенда |
|---|---|
| wal_level | replica або logical |
| max_wal_senders | щонайменше 2 (pg_basebackup -X stream потребує два з'єднання) |
| max_replication_slots | щонайменше 1 |
| hot_standby | on |
| listen_addresses | Адреса, доступна з інших Pod (у нашому образі очікуємо *) |
| password_encryption | scram-sha-256 |
| synchronous_standby_names | порожнє значення |

У стандартній конфігурації образу PostgreSQL 18 параметри достатні. Якщо необхідні значення не виконуються, з'ясуйте причину до продовження: wal_level, max_wal_senders, max_replication_slots, hot_standby і listen_addresses потребують перезапуску сервера при зміні. Не перезапускаємо Primary без потреби.

### 4.2. Реплікаційна роль

Виконайте в тому ж psql:

~~~sql
CREATE ROLE lab_repl WITH LOGIN REPLICATION;
\password lab_repl
~~~

Для цієї ізольованої лабораторії двічі введіть пароль **lab-repl-only-change-me**. Команда psql \password не вимагає записувати пароль у SQL-скрипт.

~~~sql
SELECT rolname, rolcanlogin, rolreplication, rolsuper
FROM pg_roles
WHERE rolname = 'lab_repl';

ALTER SYSTEM SET max_slot_wal_keep_size = '256MB';
SELECT pg_reload_conf();
\q
~~~

Очікуємо rolcanlogin=t, rolreplication=t, rolsuper=f. Це окремий обліковий запис, а не суперкористувач. Привілей REPLICATION дає доступ до фізичної копії кластера та WAL, тому облікові дані потребують захисту.

### 4.3. Доступ через pg_hba.conf

Перевіримо Pod CIDR вузлів:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get nodes -o custom-columns=NODE:.metadata.name,POD-CIDR:.spec.podCIDR
~~~

Стандартний IPv4 Pod subnet kind — 10.244.0.0/16. Перевірте, що адреси ваших Pod входять до нього. Якщо кластер створений з іншим CIDR, замініть мережу в наступній команді на фактичну. У production дозволяють лише потрібні джерела, ізолюють мережу, використовують TLS та окремий механізм керування секретами.

Відкриємо shell виключно на postgres-0:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-0 -- bash
~~~

~~~bash
# Перевіряємо середовище всередині Pod перед зміною даних.
echo "$PGDATA"
grep -vE '^[[:space:]]*(#|$)' "$PGDATA/pg_hba.conf"

RULE='host replication lab_repl 10.244.0.0/16 scram-sha-256'
grep -Fxq "$RULE" "$PGDATA/pg_hba.conf" || printf '\n%s\n' "$RULE" >> "$PGDATA/pg_hba.conf"
exit
~~~

Правило визначає TCP-з'єднання (host), спеціальний тип підключення для фізичної реплікації (replication), обліковий запис, мережу джерела та метод автентифікації.

pg_hba.conf перевіряється зверху вниз до першого відповідного правила; якщо раніше було додано правило, яке вже охоплює цей тип з'єднання, перевірте порядок. Загальний database-матч all не охоплює фізичне replication-з'єднання.

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-0 -- psql -U labadmin -d labdb
~~~

~~~sql
SELECT line_number, type, database, user_name, address, auth_method, error
FROM pg_hba_file_rules
WHERE error IS NOT NULL OR 'replication' = ANY(database);

SELECT pg_reload_conf();
SHOW max_slot_wal_keep_size;
\q
~~~

Не повинно бути помилок у колонці error. Після reload, якщо параметр ще показує старе значення, повторіть SHOW через декілька секунд. Зміни pg_hba.conf та postgresql.auto.conf зберігаються на PVC Primary.

### 4.4. Створення слота

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-0 -- psql -U labadmin -d labdb
~~~

~~~sql
SELECT * FROM pg_create_physical_replication_slot('postgres_1');

SELECT slot_name, slot_type, active, restart_lsn, wal_status
FROM pg_replication_slots;
\q
~~~

Слот має тип physical. Спочатку active=false, restart_lsn може бути NULL: ми ще не почали використання слота, а негайне резервування WAL не запрошували. Не видаляйте слот під час роботи Standby. Якщо проходите повторну спробу після перерваної базової копії, перевірте наявність і стан слота, не створюйте його вдруге.

## 5. Крок 2. Зупинка незалежного postgres-1

Не можна копіювати файли нової бази поверх PGDATA працюючого сервера.

StatefulSet зменшує кількість Pod у порядку спадання ordinal. Масштабуємо його з 2 до 1:

~~~bash
# Контрольовано змінюємо кількість Pod у лабораторному namespace.
kubectl scale statefulset postgres -n postgres-lab --replicas=1
kubectl get pods -n postgres-lab -l app=postgres-stateful -w
~~~

Дочекайтеся видалення postgres-1, завершіть watch (Ctrl+C). Перевірте явно:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pod postgres-1 -n postgres-lab
kubectl get pod postgres-0 -n postgres-lab
kubectl get pvc data-postgres-1 -n postgres-lab
~~~

Перша команда має повернути NotFound, Primary має бути Running/Ready, а PVC Standby — Bound. Retain у Part 03 зберігає PVC при масштабуванні вниз.

**Не переходьте до наступного кроку, доки postgres-1 існує.** RWO не гарантує, що два Pod на одному worker не змонтують один том.

## 6. Крок 3. Підготовка PGDATA Standby

### 6.1. Тимчасовий допоміжний Pod

Створимо [bootstrap Pod](manifests/01-standby-bootstrap.yaml), який монтує тільки data-postgres-1 і запускає sleep замість стандартного entrypoint PostgreSQL. Цей Pod не запускає СУБД, тому можна безпечно підготувати файли.

~~~bash
# Застосовуємо маніфести цього кроку до лабораторного кластера.
kubectl apply -f part04/manifests/01-standby-bootstrap.yaml
kubectl wait --for=condition=Ready pod/postgres-standby-bootstrap -n postgres-lab --timeout=180s
kubectl get pod postgres-standby-bootstrap -n postgres-lab -o wide
kubectl get statefulset postgres -n postgres-lab
kubectl exec -it -n postgres-lab postgres-standby-bootstrap -- bash
~~~

Локальний PV змушує scheduler враховувати прив'язку до worker, на якому був postgres-1. Мітку app=postgres-stateful допоміжному Pod не призначаємо, тому він не стає backend для postgres-headless.

Усі команди в наступних трьох пунктах виконуйте **всередині цього допоміжного Pod**, а не в Primary.

### 6.2. Збереження старого незалежного PGDATA

Перевіримо шлях і наявність вільного місця:

~~~bash
# Перевіряємо середовище всередині Pod перед зміною даних.
echo "$PGDATA"
ls -ld "$PGDATA"
cat "$PGDATA/PG_VERSION"
df -h /var/lib/postgresql
du -sh "$PGDATA"
id
~~~

Очікуємо /var/lib/postgresql/18/docker, версію 18 та root у допоміжному контейнері. Старий PGDATA відкладемо перейменуванням у сусідній каталог docker.part03. Це не резервна копія (той самий диск), але дозволяє не видаляти дані безпосередньо. Переконайтеся, що для старих файлів і базової копії вистачає дискового простору.

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
(
    set -e
    test "$HOSTNAME" = postgres-standby-bootstrap
    test "$PGDATA" = /var/lib/postgresql/18/docker
    test -f "$PGDATA/PG_VERSION"
    test ! -e "${PGDATA}.part03"
    mv "$PGDATA" "${PGDATA}.part03"
    install -d -m 0700 -o postgres -g postgres "$PGDATA"
)
~~~

Якщо команда завершилася помилкою, зупиніться; не запускайте наступну команду, поки не встановите причину. Не видаляйте старий PVC. PostgreSQL Standby використовуватиме тільки новий PGDATA, а не docker.part03.

### 6.3. Файл пароля для WAL receiver

Пароль знадобиться не лише pg_basebackup, а й після перезапуску Standby. Збережемо його в окремому файлі на цьому самому PVC, поза каталогом PGDATA (щоб він не заважав перевірці порожнього каталогу).

~~~bash
# Перевіряємо середовище всередині Pod перед зміною даних.
read -rsp 'Replication password: ' REPL_PASSWORD
echo
(
    umask 077
    printf 'postgres-0.postgres-headless:5432:replication:lab_repl:%s\n' "$REPL_PASSWORD" > /var/lib/postgresql/18/replication.pgpass
)
unset REPL_PASSWORD
chown postgres:postgres /var/lib/postgresql/18/replication.pgpass
chmod 0600 /var/lib/postgresql/18/replication.pgpass
ls -l /var/lib/postgresql/18/replication.pgpass
~~~

Введіть той самий лабораторний пароль, що у кроці 4.2. Формат файла — hostname:port:database:user:password. Для фізичної реплікації в полі database використовуємо replication. Права 0600 потрібні libpq для використання password file. Для паролів із двокрапкою або зворотною косою рискою потрібно додаткове екранування; наш лабораторний пароль цих символів не містить.

У production файл із паролем має створюватися з керованого Secret та із захищеними правами. Тут формуємо його вручну для демонстрації механізму.

### 6.4. Фізична базова копія

~~~bash
# Створюємо фізичну базову копію Primary у порожній PGDATA Standby.
gosu postgres pg_basebackup \
  --dbname="host=postgres-0.postgres-headless port=5432 user=lab_repl application_name=postgres-1 passfile=/var/lib/postgresql/18/replication.pgpass" \
  --pgdata="$PGDATA" \
  --format=plain \
  --wal-method=stream \
  --slot=postgres_1 \
  --write-recovery-conf \
  --progress \
  --no-password
~~~

| Параметр | Призначення |
|---|---|
| gosu postgres | Запускає утиліту від системного користувача postgres, власника PGDATA |
| --dbname | Параметри replication-з'єднання з конкретним postgres-0 через стабільний DNS |
| --pgdata | Цільовий порожній каталог на PVC Standby |
| --format=plain | Копіює файли у звичайну структуру каталогів PostgreSQL |
| --wal-method=stream (-X stream) | Отримує необхідний WAL паралельно з базовою копією |
| --slot=postgres_1 (-S) | Використовує створений раніше фізичний слот |
| --write-recovery-conf (-R) | Створює standby.signal та додає primary_conninfo, primary_slot_name до postgresql.auto.conf |
| --progress (-P) | Показує прогрес |
| --no-password (-w) | Не запитує пароль інтерактивно: використовує passfile |

Не запускайте PostgreSQL до успішного завершення pg_basebackup (код виходу 0). У разі помилки дивіться розділ 11.

Перевіримо результат:

~~~bash
# Перевіряємо середовище всередині Pod перед зміною даних.
ls -l "$PGDATA/standby.signal"
cat "$PGDATA/PG_VERSION"
grep -E '^primary_(conninfo|slot_name)' "$PGDATA/postgresql.auto.conf"
gosu postgres pg_controldata "$PGDATA" | grep 'Database system identifier'
exit
~~~

У primary_conninfo має бути host=postgres-0.postgres-headless, user=lab_repl, application_name=postgres-1 і passfile з абсолютним шляхом. У primary_slot_name — postgres_1. Пароль відкритим текстом у primary_conninfo не записуємо.

## 7. Крок 4. Запуск Standby

Спочатку видаліть допоміжний Pod, який монтує том. Дочекайтеся завершення видалення:

~~~bash
# Видаляємо лише вказаний лабораторний Pod для контрольованої перевірки.
kubectl delete pod postgres-standby-bootstrap -n postgres-lab --wait=true
kubectl get pod postgres-standby-bootstrap -n postgres-lab
~~~

Очікуємо NotFound. Лише після цього повертаємо другу репліку StatefulSet:

~~~bash
# Контрольовано змінюємо кількість Pod у лабораторному namespace.
kubectl scale statefulset postgres -n postgres-lab --replicas=2
kubectl rollout status statefulset/postgres -n postgres-lab --timeout=300s
kubectl get pods -n postgres-lab -l app=postgres-stateful -o wide
kubectl logs postgres-1 -n postgres-lab --tail=50
~~~

Контролер створює postgres-1 та підключає той самий PVC data-postgres-1. Оскільки там є вже підготовлений PGDATA, entrypoint не виконує initdb. PostgreSQL знаходить standby.signal та запускає recovery. У логах очікуємо повідомлення про перехід у standby mode, готовність до read-only connections та початок streaming WAL (конкретні LSN відрізнятимуться).

StatefulSet не знає, що всередині Pod змінено роль PostgreSQL. Він керує тим самим контейнерним шаблоном; поведінка серверів тепер визначається їхніми файлами на окремих PVC.

## 8. Крок 5. Перевірка реплікації

### 8.1. Ролі та ідентичність

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-0 -- psql -U labadmin -d labdb -c "SELECT pg_is_in_recovery(), system_identifier FROM pg_control_system();"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT pg_is_in_recovery(), system_identifier FROM pg_control_system();"
~~~

Тепер очікуємо:

| Вузол | pg_is_in_recovery | system_identifier |
|---|---|---|
| postgres-0 | f | Однаковий на обох |
| postgres-1 | t | Однаковий на обох |

Збіг system_identifier доводить спільне фізичне походження, але сам по собі не доводить, що streaming працює зараз. Перевіримо статистику з'єднання.

### 8.2. На Primary

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-0 -- psql -U labadmin -d labdb
~~~

~~~sql
SELECT application_name, client_addr, state, sync_state,
       sent_lsn, write_lsn, flush_lsn, replay_lsn
FROM pg_stat_replication;

SELECT slot_name, slot_type, active, restart_lsn, wal_status
FROM pg_replication_slots;
\q
~~~

Очікуємо рядок application_name=postgres-1, state=streaming, sync_state=async, активний physical slot postgres_1. На початку можливий стан catchup, поки Standby наздоганяє Primary.

### 8.3. На Standby

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-1 -- psql -U labadmin -d labdb
~~~

~~~sql
SELECT status, sender_host, sender_port, slot_name,
       flushed_lsn, latest_end_lsn
FROM pg_stat_wal_receiver;

SELECT pg_last_wal_receive_lsn() AS received,
       pg_last_wal_replay_lsn() AS replayed,
       pg_is_wal_replay_paused() AS paused;
\q
~~~

Очікуємо status=streaming, sender_host=postgres-0.postgres-headless, slot_name=postgres_1 та paused=false. Якщо рядка немає, receiver зараз не підключений.

## 9. Крок 6. Перевірка реплікації даних

### 9.1. Початковий стан після базової копії

Якщо виконано тестові SQL-запити Part 03:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-0 -- psql -U labadmin -d labdb -c "SELECT * FROM stateful_probe;"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT * FROM stateful_probe;"
~~~

Обидва сервери повинні повернути рядок data from postgres-0. Старий незалежний рядок data from postgres-1 більше не належить активному PGDATA.

### 9.2. Нова транзакція після запуску реплікації

На Primary:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-0 -- psql -U labadmin -d labdb
~~~

~~~sql
CREATE TABLE IF NOT EXISTS replication_probe (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    message text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO replication_probe(message)
VALUES ('streaming replication is working')
RETURNING *;

SELECT pg_current_wal_lsn() AS target_lsn;
\q
~~~

Запам'ятайте target_lsn після успішного INSERT (у psql за замовчуванням autocommit).

На Standby:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-1 -- psql -U labadmin -d labdb
~~~

~~~sql
SELECT pg_last_wal_replay_lsn() AS replayed_lsn;
SELECT * FROM replication_probe ORDER BY id;
\q
~~~

Якщо таблиця або рядок ще не з'явилися, повторіть за кілька секунд: реплікація асинхронна. Для строгішої перевірки порівняйте replayed_lsn із target_lsn, отриманим після COMMIT: на тій самій timeline standby має досягнути або перевищити цю позицію.

### 9.3. Спроба запису на Standby

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "INSERT INTO replication_probe(message) VALUES ('standby write test');"
~~~

Очікувана помилка:

~~~text
ERROR: cannot execute INSERT in a read-only transaction
~~~

Це запланований негативний тест, а не помилка налаштування.

### 9.4. Відставання в байтах WAL

На Primary:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-0 -- psql -U labadmin -d labdb
~~~

~~~sql
SELECT application_name, state, sync_state,
       pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS replay_lag_bytes
FROM pg_stat_replication;
\q
~~~

Нуль або невелике значення в спокійній лабораторії є нормальним. Це різниця позицій WAL у байтах, не кількість транзакцій і не час. Значення може змінюватися в процесі роботи.

## 10. Крок 7. Перевірка збереження ролі після заміни Pod

Видалимо саме Standby (не Primary і не PVC):

~~~bash
# Видаляємо лише вказаний лабораторний Pod для контрольованої перевірки.
kubectl delete pod postgres-1 -n postgres-lab
kubectl get pods -n postgres-lab -l app=postgres-stateful -w
~~~

Дочекайтеся нового postgres-1 у стані 1/1 Running. Зупиніть watch (Ctrl+C).

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT pg_is_in_recovery();"
kubectl exec -n postgres-lab postgres-0 -- psql -U labadmin -d labdb -c "SELECT application_name, state, sync_state FROM pg_stat_replication;"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT * FROM replication_probe;"
~~~

Після відновлення з'єднання очікуємо recovery=true та streaming. Пароль, standby.signal і параметри primary_conninfo збережені на PVC; повторно робити pg_basebackup не потрібно, доки Standby має можливість отримати необхідний WAL.

## 11. Діагностика та повторна спроба

| Симптом | Що перевірити |
|---|---|
| Bootstrap Pod Pending | Чи існує PVC data-postgres-1, чи доступний прив'язаний worker |
| no pg_hba.conf entry for replication connection | Фактичний Pod CIDR, правило pg_hba.conf та reload на Primary |
| password authentication failed | Пароль ролі lab_repl, формат і права replication.pgpass |
| directory exists but is not empty | Чи справді новий PGDATA порожній |
| Standby приймає запис | Наявність standby.signal у PGDATA; чи запущено потрібний сервер |
| requested WAL segment has already been removed | Стан слота, wal_status, обмеження збереження WAL |
| pg_stat_replication порожній | Логи Standby, DNS, роль, пароль, pg_hba.conf |
| Немає результату SELECT на Standby | Чи є streaming, чи відтворюється WAL, чи транзакцію зафіксовано |

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl logs postgres-0 -n postgres-lab --tail=100
kubectl logs postgres-1 -n postgres-lab --tail=100
kubectl describe pod postgres-standby-bootstrap -n postgres-lab
~~~

Якщо pg_basebackup завершився помилкою, StatefulSet має залишатися з replicas=1. Виправте причину, переконайтеся, що допоміжний Pod є єдиним користувачем data-postgres-1. Якщо цільовий каталог містить часткові файли, відкладіть його окремо, створіть новий порожній PGDATA з власником postgres та правами 0700; не торкайтеся docker.part03. Повторіть крок 6.4 із тим самим слотом, якщо він існує і не є втраченим. Якщо слот має wal_status=lost, його потрібно перевірити і перестворити, поки немає активного споживача. Не масштабуйте StatefulSet до двох Pod після невдалого копіювання.

Не застосовуйте повторно маніфест StatefulSet із Part 03 під час підготовки: він встановить replicas=2 і може передчасно запустити Standby. Не видаляйте PVC для діагностики.

## 12. Підсумок та перехід до Part 05

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get sts,pods,pvc,svc -n postgres-lab -o wide
~~~

На завершення залишаємо:

- postgres-0 — Primary;
- postgres-1 — фізичний Hot Standby;
- обидва PVC та Headless Service;
- слот postgres_1 на Primary;
- допоміжний Pod видалено;
- старий Deployment postgres-demo з replicas=0.

Старий каталог docker.part03 збережений локально для навчального експерименту, але не використовується. Він займає дисковий простір і не є backup. Не плутайте його з активним PGDATA.

Тепер PostgreSQL має реплікацію, але ще не має автоматичного failover. Headless Service не знає, який вузол є Primary, а StatefulSet не виконує promotion. У Part 05 організуємо окрему стабільну адресу для клієнтів, яка веде до поточного Primary.

## 13. Контрольні запитання

1. Чому не можна підключити незалежний postgres-1 до фізичної реплікації без базової копії?
2. Чим pg_basebackup відрізняється від pg_dump?
3. Для чого потрібні standby.signal, primary_conninfo та primary_slot_name?
4. Чому replication є спеціальним значенням у pg_hba.conf?
5. Чому для pg_basebackup -X stream потрібно два WAL sender-з'єднання?
6. Чим відрізняються write_lsn, flush_lsn і replay_lsn?
7. Чому активний replication slot не гарантує відсутності втрати транзакцій?
8. Що зберігає роль Standby після пересоздання Pod?
9. Чому працездатна асинхронна реплікація ще не означає автоматичний HA?

## 14. Документація

- [PostgreSQL 18 — Log-Shipping Standby Servers](https://www.postgresql.org/docs/18/warm-standby.html)
- [PostgreSQL 18 — pg_basebackup](https://www.postgresql.org/docs/18/app-pgbasebackup.html)
- [PostgreSQL 18 — Replication settings](https://www.postgresql.org/docs/18/runtime-config-replication.html)
- [PostgreSQL 18 — pg_hba.conf](https://www.postgresql.org/docs/18/auth-pg-hba-conf.html)
- [PostgreSQL 18 — Password File](https://www.postgresql.org/docs/18/libpq-pgpass.html)
- [PostgreSQL 18 — Monitoring Database Activity](https://www.postgresql.org/docs/18/monitoring-stats.html)
- [Kubernetes — StatefulSets](https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/)
