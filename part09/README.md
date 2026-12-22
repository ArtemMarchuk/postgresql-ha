# Практична частина 09. Patroni та автоматизація HA PostgreSQL у Kubernetes

**Курс:** Адміністрування та захист баз даних  
**Середовище:** kind · PostgreSQL 18.7 · Patroni 4.1.6  
**Попередній етап:** [Part 08 — перевірка даних після failover](../part08/README.md)  
**Поточний етап:** 9 із 9 — автоматизація раніше виконаних вручну операцій.

## 1. Мета заняття

У Part 01–08 ми поетапно створили stateful-екземпляри PostgreSQL, налаштували фізичну реплікацію, виділили клієнтський Service, змоделювали відмову та вручну виконали promotion.

Тепер ті самі функції координуватиме Patroni. Побудуємо окремий кластер із двома PostgreSQL-екземплярами під керуванням Patroni та Kubernetes API як DCS; перевіримо автоматичне переключення після відмови worker.

Не використовуємо CloudNativePG, Helm або сторонній оператор. Залишаємо звичайні Kubernetes-ресурси, щоб бачити механізми. Не додаємо окремий etcd: Patroni використовує Kubernetes ConfigMap для зберігання розподіленого стану.

**Для 90-хвилинної лекції:** підготуйте чистий кластер, образ PostgreSQL + Patroni та готову репліковану топологію заздалегідь (розділи 3–7). На лекції поясніть архітектуру, покажіть DCS, запустіть тестові запити та моделювання відмови (розділи 8–9). Орієнтовно 15 хвилин для живої демонстрації; повний самостійний запуск потребує більше часу. Повернення старого вузла — додатковий експеримент.

## 2. Теорія: яку частину роботи виконує Patroni

![Архітектура Patroni та Kubernetes DCS](diagrams/patroni-architecture.svg)

[Відкрити схему окремо](diagrams/patroni-architecture.svg)

Patroni — HA-менеджер для PostgreSQL. Він запускає та контролює локальний PostgreSQL, координує ролі учасників через DCS, використовує стандартні механізми PostgreSQL для реплікації та promotion.

| Завдання | Part 01–08 | Part 09 |
|---|---|---|
| Створення Pod та PVC | StatefulSet | StatefulSet |
| Початкова ініціалізація | initdb з контейнерного entrypoint | Patroni керує initdb |
| Створення Standby | Ручний pg_basebackup | Patroni запускає базову копію |
| Ролі Primary/Standby | Рішення адміністратора | Координація через leader lock у DCS |
| Promotion | pg_promote() вручну | Patroni виконує promotion відповідного кандидата |
| Мітка ролі Pod | kubectl label | Patroni оновлює мітку |
| Клієнтська адреса | ClusterIP Service | Той самий принцип Service selector |
| Повторне підключення | Клієнт | Як і раніше, клієнт |

### 2.1. DCS та leader lock

DCS (Distributed Configuration Store) — спільне узгоджене сховище координаційного стану, а не сховище файлів PostgreSQL. У нашій конфігурації Patroni використовує Kubernetes API та об'єкти ConfigMap. Kubernetes зберігає їх у власному etcd, але ми не створюємо окремий etcd для PostgreSQL.

У ConfigMap, які створює Patroni, metadata.annotations містить інформацію про лідера, конфігурацію та історію кластера. Окремі відомості про учасників розміщуються в анотаціях Pod.

Учасники регулярно перевіряють та оновлюють DCS. Primary утримує leader lock і поновлює його. Якщо лідер перестає поновлювати ключ, після закінчення періоду його дії придатний Standby може одержати ключ та перейти в Primary.

Kubernetes API забезпечує узгоджені операції запису ресурсів, включно з перевіркою resourceVersion, що дозволяє Patroni координувати конкурентний доступ до ключа. Не слід вручну редагувати або видаляти DCS-об'єкти для прискорення переключення.

Ми свідомо вибрали ConfigMaps mode (use_endpoints=false): студент бачить окремий ключ DCS і незалежний Service із selector. У Patroni також існує Endpoints mode; він не потрібен для цього заняття.

### 2.2. Цикл HA та обмеження

![Цикл автоматичного failover](diagrams/patroni-failover.svg)

Параметри у нашому bootstrap:

| Параметр | Значення | Для чого |
|---|---:|---|
| ttl | 30 с | Термін дії leader lock |
| loop_wait | 5 с | Типовий інтервал між HA-циклами |
| retry_timeout | 10 с | Час повторних спроб операцій DCS/PostgreSQL |
| maximum_lag_on_failover | 1 048 576 байтів | Обмеження відставання кандидата за відомою Patroni позицією WAL |
| check_timeline | true | Перевірка timeline кандидата |
| synchronous_mode | false | Асинхронна реплікація |
| failsafe_mode | false | Не вмикаємо спеціальний DCS failsafe режим |

Має виконуватися loop_wait + 2 × retry_timeout ≤ ttl. У нас 5 + 20 ≤ 30. TTL не є гарантованим RTO: впливають фактичний момент останнього поновлення ключа, стан кандидата, promotion, readiness, оновлення Service та повторне підключення.

maximum_lag_on_failover — критерій придатності кандидата на основі відомих Patroni позицій, а не жорстка гарантія відсутності втрат за асинхронної реплікації.

При втраті можливості поновити ключ Patroni намагається припинити роль Primary. У production для сильніших гарантій потрібні надійні DCS, fencing/watchdog та відповідна інфраструктура. У цьому kind-стенді watchdog явно вимкнено, а відмову моделюємо контрольованою зупинкою Docker worker. Не розглядаємо довільні мережеві розділення або зависання Patroni.

Один control-plane kind — єдина точка відмови Kubernetes API/DCS. Два worker існують на одному фізичному хості, PVC локальні, резервне копіювання та TLS для клієнтів не налаштовані. Це навчальний стенд, а не production HA.

## 3. Створення окремого стенда

Не запускайте старий worker ручного стенда Part 08. Створимо інший kind-кластер pg-patroni-lab, тому жоден об'єкт чи PVC попереднього кластера не буде зачеплено.

Потрібні Docker, kind і kubectl, доступ до Docker Hub, PyPI та Debian-репозиторіїв під час побудови образу. Врахуйте ресурси двох kind-кластерів. Якщо старий стенд більше не потрібен, його можна окремо видалити свідомо після завершення Part 08, але це видалить його локальні дані; у цьому керівництві старий кластер не видаляємо.

Усі команди виконуємо з кореня репозиторію у Bash. Використовуємо явний контекст для kubectl, щоб уникнути випадкових змін ручного стенда.

~~~bash
# Створюємо окремий kind-кластер з конфігурації цього етапу.
kind create cluster --config part09/kind-cluster.yaml
kubectl --context kind-pg-patroni-lab get nodes -o wide
kubectl --context kind-pg-patroni-lab get nodes -o "custom-columns=NAME:.metadata.name,POD-CIDR:.spec.podCIDR"
~~~

Очікуємо один control-plane та два Ready worker. Стандартний kind Pod subnet — 10.244.0.0/16. У Patroni pg_hba використаємо саме цю мережу. Якщо змінили Pod subnet у kind, скоригуйте pg_hba до першого bootstrap.

Встановимо local-path provisioner, як у Part 01:

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.39/deploy/local-path-storage.yaml
kubectl --context kind-pg-patroni-lab -n local-path-storage rollout status deployment/local-path-provisioner --timeout=180s
kubectl --context kind-pg-patroni-lab get storageclass local-path
~~~

## 4. Образ PostgreSQL + Patroni

У попередніх частинах офіційний entrypoint запускав initdb і PostgreSQL самостійно. Тепер не можна дозволяти цьому entrypoint створювати незалежні бази: процесом ініціалізації та запуском PostgreSQL повинен керувати Patroni.

Відкрийте [Dockerfile](image/Dockerfile) та [entrypoint.sh](image/entrypoint.sh).

Образ побудовано на postgres:18.7-bookworm. Python venv містить Patroni 4.1.6 та драйвер psycopg3 з Kubernetes залежностями. Власний entrypoint створює необхідні каталоги на PVC і через gosu запускає Patroni від користувача postgres. Patroni є головним процесом контейнера, PostgreSQL — керованим процесом.

~~~bash
# Збираємо локальний образ із зафіксованими версіями PostgreSQL і Patroni.
docker build -t pg-patroni-lab:18.7-4.1.6 part09/image
docker run --rm --entrypoint patroni pg-patroni-lab:18.7-4.1.6 --version
docker run --rm --entrypoint postgres pg-patroni-lab:18.7-4.1.6 --version
kind load docker-image pg-patroni-lab:18.7-4.1.6 --name pg-patroni-lab
~~~

Очікуємо Patroni 4.1.6 і PostgreSQL 18.7. Маніфести використовують imagePullPolicy: Never, оскільки образ побудований локально й завантажений до kind.

Версії верхнього рівня зафіксовані, але Docker base tag та транзитивні Python/apt залежності не зафіксовано за digest/hashes. Для production потрібна повністю відтворювана та перевірена збірка.

## 5. Підготовка Kubernetes-ресурсів

| Файл | Призначення |
|---|---|
| [00-namespace.yaml](manifests/00-namespace.yaml) | Окремий namespace patroni-lab |
| [01-secret.yaml](manifests/01-secret.yaml) | Паролі суперкористувача, реплікації, REST API та клієнтської ролі |
| [02-rbac.yaml](manifests/02-rbac.yaml) | ServiceAccount, Role, RoleBinding для DCS і зміни міток Pod |
| [03-config.yaml](manifests/03-config.yaml) | Локальна YAML-конфігурація Patroni |
| [04-services.yaml](manifests/04-services.yaml) | Headless та клієнтський ClusterIP Service |
| [05-statefulset.yaml](manifests/05-statefulset.yaml) | Два Patroni Pod й окремі PVC |
| [06-client.yaml](manifests/06-client.yaml) | Окремий клієнтський Pod |

Застосуємо підготовчі ресурси:

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab apply -f part09/manifests/00-namespace.yaml
kubectl --context kind-pg-patroni-lab apply -f part09/manifests/01-secret.yaml
kubectl --context kind-pg-patroni-lab apply -f part09/manifests/02-rbac.yaml
kubectl --context kind-pg-patroni-lab apply -f part09/manifests/03-config.yaml
kubectl --context kind-pg-patroni-lab apply -f part09/manifests/04-services.yaml
~~~

### 5.1. RBAC без cluster-admin

Patroni використовує ServiceAccount patroni. Role дозволяє читати й оновлювати ConfigMaps для DCS, а також знаходити Pod та змінювати їхні метадані. Дозволи обмежені namespace patroni-lab, cluster-admin не використовується. bypass_api_service=false означає, що Patroni підключається через Kubernetes Service API, без прямого виявлення адрес API-вузлів.

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab auth can-i create configmaps -n patroni-lab --as=system:serviceaccount:patroni-lab:patroni
kubectl --context kind-pg-patroni-lab auth can-i patch pods -n patroni-lab --as=system:serviceaccount:patroni-lab:patroni
kubectl --context kind-pg-patroni-lab auth can-i delete nodes --as=system:serviceaccount:patroni-lab:patroni
~~~

Очікуємо yes, yes, no. Оскільки ConfigMaps mode потребує прав на створення ресурсів, Role не обмежена конкретними іменами ConfigMap; окремий namespace зменшує область доступу.

### 5.2. Конфігурація Patroni

У patroni-settings зберігається файл patroni.yml для всіх Pod. Особливі параметри кожного екземпляра надходять із Downward API (ім'я Pod, namespace, IP). Паролі беруться із Secret через змінні середовища.

- scope: pg-ha — ім'я кластера Patroni, а не kind;
- kubernetes.labels і scope_label — ідентифікація спільного набору Pod та DCS-ресурсів;
- role_label: postgres-role — мітка для Service selector;
- postgresql.connect_address та restapi.connect_address — адреси конкретного Pod;
- bootstrap.dcs — початкові динамічні параметри, що записуються у DCS один раз;
- bootstrap.initdb — UTF-8 та data checksums;
- use_pg_rewind=true та wal_log_hints=on — підтримка майбутнього повернення старого лідера як Replica;
- use_slots=true — Patroni керує replication slots;
- `pg_hba` окремо дозволяє SCRAM replication connection для `127.0.0.1/32`: Patroni 4.1.6 використовує локальне replication-з'єднання, щоб визначити timeline і LSN кандидата перед promotion;
- remove_data_directory_on_rewind_failure=false та remove_data_directory_on_diverged_timelines=false — не дозволяємо автоматично видаляти старий PGDATA при невдалому rewind.

Після bootstrap редагування `bootstrap.dcs` у файлі не змінить діючу конфігурацію в DCS. Це стосується і списку `postgresql.pg_hba`: повторний `kubectl apply` оновить ConfigMap `patroni-settings`, але вже створений кластер продовжить використовувати стару dynamic configuration з DCS. Для чинного кластера використовуйте `patronictl edit-config` або REST API; для disposable-стенда виконайте чисту перебудову. Така поведінка описана в [Patroni — Bootstrap configuration](https://patroni.readthedocs.io/en/latest/yaml_configuration.html#bootstrap-configuration).

Лабораторні паролі опубліковані в Secret лише для відтворення стенда. REST API має Basic auth для небезпечних операцій; HTTP без TLS, а Secret у репозиторії — не production-підхід. Не відкривайте TCP 8008 назовні.

## 6. Запуск Patroni

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab apply -f part09/manifests/05-statefulset.yaml
kubectl --context kind-pg-patroni-lab -n patroni-lab get pods -w
~~~

Дочекайтеся обох Ready Pod та завершіть watch (Ctrl+C):

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab rollout status statefulset/patroni --timeout=300s
kubectl --context kind-pg-patroni-lab -n patroni-lab get pods -L postgres-role -o wide
kubectl --context kind-pg-patroni-lab -n patroni-lab get pvc
~~~

На відміну від Part 03, Pod-и створюються за політикою Parallel. Не припускаємо, що patroni-0 стане лідером: це визначає DCS. Anti-affinity розміщує Pod на різних worker. Readiness використовує REST API /readiness, який перевіряє готовність вузла Patroni. Мітку postgres-role встановлює сам Patroni, не StatefulSet template.

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab exec patroni-0 -- patronictl -c /etc/patroni/patroni.yml list pg-ha
~~~

Очікуваний приклад (ролі можуть бути зворотними):

~~~text
+ Cluster: pg-ha ------------------------------+
| Member    | Host       | Role    | State     |
+-----------+------------+---------+-----------+
| patroni-0 | 10.244.x.y | Leader  | running   |
| patroni-1 | 10.244.z.w | Replica | streaming |
+-----------+------------+---------+-----------+
~~~

У таблиці patronictl також будуть timeline та lag; формат колонок залежить від версії. Не переходьте до відмови, поки немає одного Leader та однієї здорової Replica із streaming.

### 6.1. Дослідження DCS

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab get configmap -l app=patroni,cluster-name=pg-ha
kubectl --context kind-pg-patroni-lab -n patroni-lab get configmap pg-ha-leader -o yaml
kubectl --context kind-pg-patroni-lab -n patroni-lab get configmap pg-ha-config -o yaml
~~~

Конкретні анотації можуть змінюватися. У ConfigMap `pg-ha-leader` знайдіть leader та інформацію про поновлення ключа; у `pg-ha-config` — динамічну конфігурацію. Не редагуйте ці ресурси вручну.

### 6.2. Перевірка local replication rule перед failover

Patroni 4.1.6 визначає timeline і LSN кандидата через локальне replication-з'єднання. Перед зупинкою worker перевірте, що effective dynamic configuration містить loopback-правило:

~~~bash
# Читаємо саме dynamic configuration з DCS, а не bootstrap template у ConfigMap.
CONTROL_POD=$(kubectl --context kind-pg-patroni-lab -n patroni-lab get pod -l app=patroni,cluster-name=pg-ha -o jsonpath='{.items[0].metadata.name}')
kubectl --context kind-pg-patroni-lab -n patroni-lab exec "$CONTROL_POD" -- \
  patronictl -c /etc/patroni/patroni.yml show-config pg-ha |
  grep -F 'host replication replicator 127.0.0.1/32 scram-sha-256'
~~~

Команда має вивести правило та завершитися з кодом 0. Якщо рядка немає, **не переходьте до failover**: кандидат завершить перевірку помилками `no pg_hba.conf entry ... 127.0.0.1` і `Can not figure out my timeline`.

У disposable-стенді видаліть тільки stale-кластер і повторіть розділи 3–6 з поточної версії репозиторію:

~~~bash
# Команда видаляє pg-patroni-lab, його PVC та всі дані; pg-ha-lab не зачіпається.
kind delete cluster --name pg-patroni-lab
kind create cluster --config part09/kind-cluster.yaml
~~~

Просте повторне застосування `03-config.yaml` не виправляє вже bootstrapped DCS. Якщо дані потрібно зберегти, змініть dynamic configuration через `patronictl edit-config`, перевірте `show-config` і лише після цього повторюйте failover.

## 7. Підготовка клієнта та перевірка реплікації

Визначимо фактичний Primary та Replica:

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
LEADER=$(kubectl --context kind-pg-patroni-lab -n patroni-lab get pod -l app=patroni,cluster-name=pg-ha,postgres-role=primary -o jsonpath='{.items[0].metadata.name}')
REPLICA=$(kubectl --context kind-pg-patroni-lab -n patroni-lab get pod -l app=patroni,cluster-name=pg-ha,postgres-role=replica -o jsonpath='{.items[0].metadata.name}')
printf 'Leader: %s\nReplica: %s\n' "$LEADER" "$REPLICA"
~~~

Переконайтеся за patronictl та мітками, що є рівно один кожного типу. Порожні значення або кілька кандидатів — причина зупинитися. Усі подальші команди зі змінними виконуйте в цьому Bash-терміналі.

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab exec "$LEADER" -- gosu postgres psql -X -U postgres -d postgres -c "SELECT pg_is_in_recovery();"
kubectl --context kind-pg-patroni-lab -n patroni-lab exec "$LEADER" -- gosu postgres psql -X -U postgres -d postgres -c "SELECT application_name,state,sync_state,replay_lsn FROM pg_stat_replication;"
kubectl --context kind-pg-patroni-lab -n patroni-lab exec "$REPLICA" -- gosu postgres psql -X -U postgres -d postgres -c "SELECT pg_is_in_recovery();"
~~~

Очікуємо f, рядок streaming/async на лідері та t на Replica. Gosu запускає psql від системного користувача postgres, що відповідає локальній peer authentication.

Створимо окрему прикладну роль і базу на Primary (один раз):

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab exec -it "$LEADER" -- gosu postgres psql -X -U postgres -d postgres
~~~

~~~sql
CREATE ROLE labapp LOGIN;
\password labapp
CREATE DATABASE labdb OWNER labapp;
\q
~~~

На запит psql двічі введіть app-password із навчального Secret: lab-app-only-change-me. Команда CREATE DATABASE виконується окремо, поза блоком транзакції.

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab apply -f part09/manifests/06-client.yaml
kubectl --context kind-pg-patroni-lab -n patroni-lab wait --for=condition=Ready pod/postgres-client --timeout=180s
kubectl --context kind-pg-patroni-lab -n patroni-lab get svc postgres-primary
kubectl --context kind-pg-patroni-lab -n patroni-lab get endpointslice -l kubernetes.io/service-name=postgres-primary -o wide
kubectl --context kind-pg-patroni-lab -n patroni-lab exec postgres-client -- psql -X -w -c "SELECT inet_server_addr(), pg_is_in_recovery();"
~~~

Service повинен мати один готовий endpoint, що збігається з IP LEADER, і recovery=false. Ніяких kubectl label не виконували: Patroni сам позначив Primary.

Створимо контрольну таблицю та транзакцію:

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab exec -it postgres-client -- psql -X -w
~~~

~~~sql
CREATE TABLE IF NOT EXISTS ha_probe (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    message text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO ha_probe(message)
VALUES ('before automatic failover')
RETURNING *;
\q
~~~

Перевіримо на Replica:

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab exec "$REPLICA" -- gosu postgres psql -X -U postgres -d labdb -c "SELECT * FROM ha_probe ORDER BY id;"
~~~

Дочекайтеся появи конкретного контрольного ID на Replica до відмови. Це контрольований тест збереження запису, не доказ нульового RPO. Ознайомтеся з REST API (GET-запити) безпосередньо в Pod:

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab exec "$LEADER" -- curl -s http://127.0.0.1:8008/patroni
kubectl --context kind-pg-patroni-lab -n patroni-lab exec "$REPLICA" -- curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8008/primary
~~~

На Replica /primary має повернути не 200 (типово 503). Ця role-aware перевірка відрізняється від простого pg_isready. На LEADER /primary має повернути 200 за наявності ролі й leader lock.

## 8. Крок 1. Моделювання відмови лідера

Визначаємо actual worker старого Leader та Replica. Не припускаємо, що ordinal 0 завжди Primary.

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
OLD_NODE=$(kubectl --context kind-pg-patroni-lab -n patroni-lab get pod "$LEADER" -o jsonpath='{.spec.nodeName}')
LIVE_NODE=$(kubectl --context kind-pg-patroni-lab -n patroni-lab get pod "$REPLICA" -o jsonpath='{.spec.nodeName}')
printf 'Leader: %s on %s\nReplica: %s on %s\n' "$LEADER" "$OLD_NODE" "$REPLICA" "$LIVE_NODE"
docker inspect --format '{{.Name}} cluster={{index .Config.Labels "io.x-k8s.kind.cluster"}} running={{.State.Running}}' "$OLD_NODE" "$LIVE_NODE"
~~~

Обидва worker повинні належати pg-patroni-lab і бути running. Збережіть імена. Заздалегідь переконайтеся, що клієнт та принаймні один готовий CoreDNS Pod знаходяться поза OLD_NODE.

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab cordon "$OLD_NODE"
kubectl --context kind-pg-patroni-lab -n patroni-lab get pod postgres-client -o wide
kubectl --context kind-pg-patroni-lab -n kube-system get pods -l k8s-app=kube-dns -o wide
~~~

Якщо клієнт на OLD_NODE, пересоздайте його після cordon:

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab delete pod postgres-client --wait=true
kubectl --context kind-pg-patroni-lab apply -f part09/manifests/06-client.yaml
kubectl --context kind-pg-patroni-lab -n patroni-lab wait --for=condition=Ready pod/postgres-client --timeout=180s
~~~

Перевірте його фактичний nodeName. Якщо всі CoreDNS на OLD_NODE, до відмови пересоздайте один Pod CoreDNS після cordon та перевірте готовність заміни на доступному вузлі. Не видаляйте обидва одночасно.

В окремому терміналі запустіть короткий цикл клієнтських запитів (нове з'єднання на кожну спробу):

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab exec postgres-client -- sh -c 'for i in $(seq 1 35); do date -u +%T; timeout 8s psql -X -w -c "SELECT inet_server_addr(), pg_is_in_recovery();" || echo "CLIENT ERROR"; sleep 2; done'
~~~

В іншому терміналі можна спостерігати мітки Pod:

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab get pods -L postgres-role -o wide -w
~~~

Поверніться до Bash з OLD_NODE та LIVE_NODE. Зупиняємо тільки worker нового лабораторного кластера, на якому працював перевірений Leader. Не виконуйте команди на старому pg-ha-lab.

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
(
    set -e
    test "$OLD_NODE" != "$LIVE_NODE"
    case "$OLD_NODE" in pg-patroni-lab-worker|pg-patroni-lab-worker2) ;; *) exit 1 ;; esac
    case "$LIVE_NODE" in pg-patroni-lab-worker|pg-patroni-lab-worker2) ;; *) exit 1 ;; esac
    test "$(docker inspect --format '{{index .Config.Labels "io.x-k8s.kind.cluster"}}' "$OLD_NODE")" = pg-patroni-lab
    test "$(docker inspect --format '{{index .Config.Labels "io.x-k8s.kind.cluster"}}' "$LIVE_NODE")" = pg-patroni-lab
    test "$(docker inspect --format '{{.State.Running}}' "$LIVE_NODE")" = true
    test "$(kubectl --context kind-pg-patroni-lab -n patroni-lab get pod "$LEADER" -o jsonpath='{.metadata.labels.postgres-role}')" = primary
    test "$(kubectl --context kind-pg-patroni-lab -n patroni-lab get pod "$LEADER" -o jsonpath='{.spec.nodeName}')" = "$OLD_NODE"
    test "$(kubectl --context kind-pg-patroni-lab -n patroni-lab get pod "$REPLICA" -o jsonpath='{.spec.nodeName}')" = "$LIVE_NODE"
    date -u
    docker stop --timeout 10 "$OLD_NODE"
)
~~~

Перевірте, що старий worker exited, інший running:

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
docker inspect --format '{{.Name}} {{.State.Status}}' "$OLD_NODE" "$LIVE_NODE"
~~~

Якщо guard завершився помилкою, не продовжуйте, з'ясуйте її причину.

## 9. Крок 2. Спостерігаємо автоматичний failover

**Не виконуємо pg_promote(), kubectl label, patronictl failover або ручне редагування DCS.** Чекаємо реакції Patroni.

Із живого учасника (змінна REPLICA усе ще означає попередню Replica):

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab exec "$REPLICA" -- patronictl -c /etc/patroni/patroni.yml list pg-ha
kubectl --context kind-pg-patroni-lab -n patroni-lab get configmap pg-ha-leader -o yaml
kubectl --context kind-pg-patroni-lab -n patroni-lab logs "$REPLICA" --tail=80
~~~

Повторіть команди через декілька секунд до зміни Leader. Patroni може почати failover до того, як Kubernetes позначить старий worker NotReady. TTL та Kubernetes node-monitor — різні механізми. Старий member може ще відображатися у patronictl або API.

Перевірте роль нового Primary:

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab exec "$REPLICA" -- gosu postgres psql -X -U postgres -d labdb -c "SELECT pg_is_in_recovery(),current_setting('transaction_read_only');"
kubectl --context kind-pg-patroni-lab -n patroni-lab exec "$REPLICA" -- curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8008/primary
kubectl --context kind-pg-patroni-lab -n patroni-lab get pods -L postgres-role -o wide
kubectl --context kind-pg-patroni-lab -n patroni-lab get endpointslice -l kubernetes.io/service-name=postgres-primary -o "custom-columns=POD:.endpoints[*].targetRef.name,IP:.endpoints[*].addresses[*],READY:.endpoints[*].conditions.ready"
~~~

Очікуємо f/off, HTTP 200, роль primary для попередньої Replica. Patroni оновлює мітки Pod, а Kubernetes асинхронно оновлює EndpointSlice. Старий вимкнений worker не приймає записи, але його Pod може певний час зберігати застарілу мітку primary; поки Kubernetes не оновить readiness, можливі звернення до недоступного endpoint. Дочекайтеся, поки єдиний готовий endpoint стане новим Primary. Не виправляйте мітку вручну.

Перевіримо клієнта:

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab exec postgres-client -- psql -X -w -v ON_ERROR_STOP=1 -c "SELECT inet_server_addr(), pg_is_in_recovery();"
kubectl --context kind-pg-patroni-lab -n patroni-lab exec postgres-client -- psql -X -w -v ON_ERROR_STOP=1 -c "SELECT * FROM ha_probe ORDER BY id;"
kubectl --context kind-pg-patroni-lab -n patroni-lab exec postgres-client -- psql -X -w -v ON_ERROR_STOP=1 -c "INSERT INTO ha_probe(message) VALUES ('after automatic failover') RETURNING *;"
~~~

Очікуємо IP нового Primary, контрольний запис до відмови та успішний новий запис. Клієнт не змінював PGHOST. Не оцінюйте весь RPO за цими контрольними рядками.

Поки старий worker вимкнений, новий Primary працює без Replica. Автоматичне переключення відновило доступ, але не відновило резервування.

## 10. Додатковий експеримент: повернення старого Patroni-вузла

На відміну від Part 07, саме Patroni керує запуском PostgreSQL на обох вузлах цього **окремого** стенда. Старий учасник має прочитати DCS, виявити нового Leader і спробувати приєднатися як Replica через pg_rewind або повторну ініціалізацію.

Перед запуском worker переконайтеся, що:

- це саме pg-patroni-lab, не старий ручний кластер;
- новий Leader утримує ключ DCS, recovery=false;
- API та DCS доступні;
- старий Pod використовував наш керований образ і entrypoint Patroni; немає окремого ручного запуску postgres.

Якщо є сумніви, залиште старий worker вимкненим. Повернення вузла — додатковий експеримент, не вимога основної демонстрації.

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab exec "$REPLICA" -- patronictl -c /etc/patroni/patroni.yml list pg-ha
kubectl --context kind-pg-patroni-lab -n patroni-lab get configmap pg-ha-leader -o yaml
docker inspect --format '{{.Name}} cluster={{index .Config.Labels "io.x-k8s.kind.cluster"}} status={{.State.Status}}' "$OLD_NODE"
~~~

Після перевірки вручну запускаємо тільки старий worker автоматизованого стенда:

~~~bash
# Визначаємо фактичні ресурси та виконуємо захищений блок перевірок.
docker start "$OLD_NODE"
kubectl --context kind-pg-patroni-lab wait --for=condition=Ready "node/$OLD_NODE" --timeout=180s
kubectl --context kind-pg-patroni-lab uncordon "$OLD_NODE"
kubectl --context kind-pg-patroni-lab -n patroni-lab get pods -L postgres-role -o wide
kubectl --context kind-pg-patroni-lab -n patroni-lab exec "$REPLICA" -- patronictl -c /etc/patroni/patroni.yml list pg-ha
~~~

Дочекайтеся відновлення об'єкта старого Pod та перевірте його логи:

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab logs "$LEADER" --tail=100
kubectl --context kind-pg-patroni-lab -n patroni-lab exec "$LEADER" -- gosu postgres psql -X -U postgres -d labdb -c "SELECT pg_is_in_recovery();"
kubectl --context kind-pg-patroni-lab -n patroni-lab exec "$REPLICA" -- gosu postgres psql -X -U postgres -d labdb -c "SELECT application_name,state,sync_state FROM pg_stat_replication;"
~~~

LEADER тут — ім'я **колишнього** Leader, а REPLICA — ім'я поточного Leader. Очікуємо, що колишній лідер стане recovery=true, з іншого боку з'явиться рядок streaming. Це відновлення резервування, а не автоматичне повернення старої ролі Primary.

pg_rewind потребує відповідних checksum/wal_log_hints та необхідного WAL. У випадку недоступності WAL або помилки Patroni не зітре старий PGDATA автоматично (обидва параметри remove_data_directory_on_*=false). Потрібне окреме рішення адміністратора. У навчальному кластері можна використати керований patronictl reinit для підтвердженої Replica, але він замінює її PGDATA; робіть це лише після перевірки ролі, збереження потрібних даних і усвідомленого підтвердження. Не виконуйте reinit на поточному Primary.

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab exec -it "$REPLICA" -- patronictl -c /etc/patroni/patroni.yml reinit pg-ha "$LEADER" --wait
~~~

Ця команда необов'язкова, лише якщо rewind не вдався і patronictl list підтверджує, що LEADER — саме колишній лідер у ролі Replica, а не Primary. Не пропускаємо інтерактивне підтвердження.

## 11. Діагностика

| Симптом | Що перевірити |
|---|---|
| ErrImageNeverPull | Чи завантажено локальний образ у потрібний kind |
| PVC Pending | local-path provisioner, worker, StorageClass |
| Patroni повідомляє 403 | ServiceAccount, RoleBinding, RBAC |
| Не створюється Replica | pg_hba, replication password, логи, Pod CIDR, мережевий доступ |
| /readiness не повертає 200 | Стан PostgreSQL/Patroni, відставання, конфігурація |
| Немає failover | DCS, TTL, стан Replica, відставання кандидата, локальне правило `pg_hba` для replication, логи Patroni (`Can not figure out my timeline`) |
| Service ще вказує на старий Pod | Стан Node та Ready, EndpointSlice, конвергенція dataplane |
| Старий вузол не повертається в streaming | Логи pg_rewind, слот, потрібний WAL; не запускайте PostgreSQL поза Patroni |

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl --context kind-pg-patroni-lab -n patroni-lab describe pod patroni-0
kubectl --context kind-pg-patroni-lab -n patroni-lab logs patroni-0 --tail=100
kubectl --context kind-pg-patroni-lab -n patroni-lab logs patroni-1 --tail=100
kubectl --context kind-pg-patroni-lab -n patroni-lab get events --sort-by=.metadata.creationTimestamp
~~~

## 12. Підсумок

Ми побачили, як звичайні Kubernetes-примітиви та PostgreSQL replication поєднуються з Patroni. Вибір лідера, promotion і підтримання ролі Pod виконуються автоматично. Клієнтський Service лишається простим Kubernetes Service; він не аналізує SQL і не виконує транзакційний retry.

Для production потрібно окремо проєктувати HA самого DCS/control-plane, storage, watchdog/fencing, синхронну реплікацію за вимогами RPO, резервне копіювання, TLS, NetworkPolicy, моніторинг та процедури rejoin. Kind на одному хості не доводить фізичну відмовостійкість.

Збережіть старий ручний стенд, якщо він ще потрібний. Якщо свідомо завершуєте роботу і дані нового стенда не потрібні, команда нижче **видаляє** новий kind-кластер та його локальні дані. Не використовуйте її для продовження тестів.

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kind delete cluster --name pg-patroni-lab
~~~

## 13. Контрольні запитання

1. Чому Kubernetes StatefulSet не може замінити Patroni?
2. Що саме зберігається у DCS, а що залишається у PGDATA?
3. Чому роль Pod визначає Patroni, а не ordinal?
4. Чим leader lock відрізняється від мітки postgres-role?
5. Чому TTL не дорівнює RTO?
6. Чому не потрібно вручну виконувати pg_promote() під час штатного автоматичного failover?
7. Чому maximum_lag_on_failover не гарантує RPO=0?
8. Чим повернення старого Patroni-вузла відрізняється від запуску старого незалежного Primary?
9. Чому єдиний control-plane залишає DCS уразливим до відмови?

## 14. Документація

- [Patroni — Using Patroni with Kubernetes](https://patroni.readthedocs.io/en/latest/kubernetes.html)
- [Patroni — YAML configuration](https://patroni.readthedocs.io/en/latest/yaml_configuration.html)
- [Patroni — Dynamic configuration](https://patroni.readthedocs.io/en/latest/dynamic_configuration.html)
- [Patroni — REST API](https://patroni.readthedocs.io/en/latest/rest_api.html)
- [Patroni — Environment configuration](https://patroni.readthedocs.io/en/latest/ENVIRONMENT.html)
- [Patroni — patronictl](https://patroni.readthedocs.io/en/latest/patronictl.html)
- [Patroni 4.1.6 — PyPI](https://pypi.org/project/patroni/4.1.6/)
- [PostgreSQL 18 — Failover](https://www.postgresql.org/docs/18/warm-standby-failover.html)
- [PostgreSQL 18 — pg_rewind](https://www.postgresql.org/docs/18/app-pgrewind.html)
