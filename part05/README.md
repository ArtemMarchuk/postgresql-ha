# Практична частина 05. Доступ до поточного Primary через Kubernetes Service

**Курс:** Адміністрування та захист баз даних  
**Середовище:** kind · Kubernetes · PostgreSQL 18.x  
**Попередній етап:** [Part 04 — фізична потокова реплікація](../part04/README.md)  
**Поточний етап:** 5 із 9 — стабільна клієнтська адреса Primary.

## 1. Мета заняття

У Part 04 ми налаштували фізичну асинхронну реплікацію: postgres-0 приймає записи, а postgres-1 отримує та відтворює WAL. Але клієнту поки потрібно знати, який саме Pod є Primary.

Створимо окремий ClusterIP Service з постійним DNS-іменем postgres-primary. Він має направляти клієнтські з'єднання лише до того екземпляра, який ми позначили як Primary. Вивчимо механізм Service selector та EndpointSlice і перевіримо його на реальному SQL-підключенні.

**Межі етапу:** роль PostgreSQL вже налаштована у Part 04. Ми не виконуємо promotion, не зупиняємо Primary та не налаштовуємо автоматичний failover. Змінюємо тільки мережеву маршрутизацію.

## 2. Теорія

### 2.1. Дві мережеві задачі

Для реплікації потрібно знати адресу конкретного джерела WAL. У Part 04 Standby використовує адресу postgres-0.postgres-headless.

Для клієнтського застосунку потрібна адреса, яка не залежить від імені конкретного Primary. Під час зміни ролей застосунок має використовувати те саме ім'я, а адміністратор або HA-компонент — змінювати backend.

![Клієнтський Service і Headless Service](diagrams/primary-service.svg)

[Відкрити схему окремо](diagrams/primary-service.svg)

| Властивість | postgres-headless | postgres-primary |
|---|---|---|
| ClusterIP | None | Виділена віртуальна IP-адреса |
| Selector | app=postgres-stateful | app=postgres-stateful, postgres-role=primary |
| Поточні готові backend | postgres-0 та postgres-1 | Тільки postgres-0 |
| DNS | Адреси endpoint та окремі імена Pod | Одна ClusterIP-адреса (для стандартного IPv4 стенда) |
| Призначення | Ідентифікація конкретного вузла, реплікація | Клієнтські з'єднання до поточного Primary |

Залишаємо обидва Service. Не потрібно змінювати primary_conninfo на postgres-primary: Standby продовжує підключатися безпосередньо до конкретного джерела WAL. Це важливо, оскільки адреса клієнтського Service згодом може почати вказувати на сам Standby після promotion.

### 2.2. Як Kubernetes Service обирає backend

Service з selector не містить заздалегідь заданого списку IP-адрес. Kubernetes шукає Pod у тому самому namespace, мітки яких відповідають selector, і підтримує відповідні EndpointSlice.

~~~yaml
selector:
  app: postgres-stateful
  postgres-role: primary
~~~

Обидві умови мають виконуватися одночасно. Перша відбирає Pod PostgreSQL нового StatefulSet. Друга — Pod, який адміністратор позначив як Primary.

EndpointSlice містить адреси backend, порти, посилання на Pod та ознаки доступності endpoint, зокрема ready. Для звичайного ClusterIP Service нові з'єднання направляються до придатних backend відповідно до стану мережевого dataplane. У типовому kind це забезпечує kube-proxy разом із мережевою конфігурацією кластера.

ClusterIP і DNS-ім'я Service не змінюються, коли змінюється набір backend, доки сам Service існує. Однак активне TCP-з'єднання не переноситься непомітно на інший PostgreSQL: клієнту після розриву доведеться встановити нове з'єднання.

### 2.3. Мітка ролі не дорівнює ролі PostgreSQL

У Kubernetes є автоматична мітка statefulset.kubernetes.io/pod-name, яка дозволяє спрямувати Service до конкретного ordinal. Якби ми використали її, Service завжди обирав би postgres-0. Це не відповідає майбутній зміні Primary.

Тому створимо власну мітку postgres-role. Проте вона є лише метаданими Kubernetes, а не результатом перевірки PostgreSQL.

| Що перевіряємо | Механізм |
|---|---|
| Сервер приймає з'єднання | pg_isready / readinessProbe |
| Сервер перебуває в recovery | SQL-функція pg_is_in_recovery() |
| Сервер доступний для звичайного запису | Recovery=false, transaction_read_only=off для відповідної сесії та права доступу |
| Pod включений до клієнтського Service | Selector, EndpointSlice та готовність endpoint |

Наш readinessProbe із Part 03 перевіряє доступність PostgreSQL, а не роль. І Primary, і Hot Standby можуть бути Ready. Kubernetes не викликає pg_is_in_recovery() при обробці Service selector.

**Правило:** перед призначенням мітки primary перевіряємо реальний стан бази. У цій роботі адміністратор відповідає за узгодженість мітки й ролі. У Part 09 цю роботу виконає HA-компонент.

## 3. Перевірка вихідного стану

Виконуємо команди з кореня репозиторію. Використовуємо кластер, namespace, StatefulSet і PVC з Part 01–04.

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl config current-context
kubectl get sts,pods,pvc,svc -n postgres-lab -o wide
~~~

Очікуємо контекст kind-pg-ha-lab та два Ready Pod StatefulSet postgres. Deployment postgres-demo залишається з replicas=0.

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-0 -- psql -U labadmin -d labdb -c "SELECT pg_is_in_recovery(), current_setting('transaction_read_only');"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT pg_is_in_recovery(), current_setting('transaction_read_only');"
kubectl exec -n postgres-lab postgres-0 -- psql -U labadmin -d labdb -c "SELECT application_name, state, sync_state FROM pg_stat_replication;"
~~~

| Pod | pg_is_in_recovery | transaction_read_only |
|---|---|---|
| postgres-0 | f | off |
| postgres-1 | t | on |

На Primary очікуємо з'єднання postgres-1 зі state=streaming і sync_state=async. Якщо ролі інші, або реплікація не працює, не призначайте мітки за цим прикладом: спочатку відновіть стан Part 04.

## 4. Крок 1. Позначаємо реальні ролі Pod

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pods -n postgres-lab -l app=postgres-stateful --show-labels
~~~

Після перевірки SQL присвоюємо мітки:

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl label pod postgres-0 -n postgres-lab postgres-role=primary --overwrite
kubectl label pod postgres-1 -n postgres-lab postgres-role=standby --overwrite
kubectl get pods -n postgres-lab -l app=postgres-stateful -L postgres-role -o wide
kubectl get pods -n postgres-lab -l app=postgres-stateful,postgres-role=primary
~~~

Очікуємо один Pod, який відповідає обом умовам: postgres-0.

~~~text
NAME         READY   STATUS    POSTGRES-ROLE
postgres-0   1/1     Running   primary
postgres-1   1/1     Running   standby
~~~

Мітки призначено конкретним об'єктам Pod. Вони не змінюють конфігурацію PostgreSQL, файли PGDATA або StatefulSet template. Не додавайте postgres-role=primary до спільного шаблону StatefulSet: це призвело б до однакової мітки на всіх його Pod.

Мітка збережеться при перезапуску контейнера в тому самому Pod, але не гарантується при видаленні та створенні нового Pod. У нашому ручному стенді після заміни Pod потрібно знову перевірити його реальну роль і відновити відповідну мітку. Це обмеження стане важливим під час наступних експериментів.

## 5. Крок 2. Створюємо ClusterIP Service

Відкрийте [01-primary-service.yaml](manifests/01-primary-service.yaml).

~~~bash
# Застосовуємо маніфести цього кроку до лабораторного кластера.
kubectl apply -f part05/manifests/01-primary-service.yaml
kubectl get svc -n postgres-lab
kubectl describe svc postgres-primary -n postgres-lab
~~~

Очікуваний фрагмент (ClusterIP буде виділено вашим кластером):

~~~text
NAME                TYPE        CLUSTER-IP      PORT(S)
postgres-demo       ClusterIP   10.96.x.x       5432/TCP
postgres-headless   ClusterIP   None            5432/TCP
postgres-primary    ClusterIP   10.96.y.y       5432/TCP
~~~

postgres-demo залишений із Part 01, його Deployment не працює. Використовуємо лише postgres-primary для клієнтського доступу до реплікованої БД.

| Поле маніфесту | Призначення |
|---|---|
| type: ClusterIP | Внутрішній сервіс Kubernetes із віртуальною IP-адресою |
| selector.app | Відбір потрібної групи Pod |
| selector.postgres-role | Відбір позначеного Primary |
| port: 5432 | Порт Service для клієнта |
| targetPort: postgres | Іменований порт контейнера зі StatefulSet Part 03 (5432) |
| protocol: TCP | Транспорт протоколу PostgreSQL |

Для клієнта всередині namespace postgres-lab достатньо короткого імені postgres-primary. Повне DNS-ім'я за стандартного cluster domain:

~~~text
postgres-primary.postgres-lab.svc.cluster.local:5432
~~~

ClusterIP доступна всередині кластера; це не публічна IP-адреса. Для клієнта з іншого namespace підійде повне DNS-ім'я або postgres-primary.postgres-lab.

## 6. Крок 3. Досліджуємо EndpointSlice

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pods -n postgres-lab -l app=postgres-stateful -o wide
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o wide
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-headless -o wide
~~~

Щоб побачити, на які саме Pod посилається клієнтський Service:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o "custom-columns=NAME:.metadata.name,POD:.endpoints[*].targetRef.name,IP:.endpoints[*].addresses[*],READY:.endpoints[*].conditions.ready"
~~~

Очікуваний приклад:

~~~text
NAME                     POD          IP            READY
postgres-primary-xxxxx   postgres-0   10.244.1.5    true
~~~

Порівняйте адресу з IP postgres-0 у виводі kubectl get pods -o wide. Headless Service має містити адреси обох готових Pod.

EndpointSlice створюється та оновлюється автоматично контролером Kubernetes. Не редагуємо його вручну.

## 7. Крок 4. Створюємо окремий клієнтський Pod

Для перевірки потрібен клієнт всередині Kubernetes, а не лише kubectl exec у Primary.

Маніфест [02-client.yaml](manifests/02-client.yaml) запускає контейнер з образом PostgreSQL 18, але замінює entrypoint на sleep infinity. Він не запускає ще один сервер PostgreSQL, а лише забезпечує доступ до утиліти psql. Не потребує PVC і не входить до selector жодного PostgreSQL Service.

~~~bash
# Застосовуємо маніфести цього кроку до лабораторного кластера.
kubectl apply -f part05/manifests/02-client.yaml
kubectl wait -n postgres-lab --for=condition=Ready pod/postgres-client --timeout=180s
kubectl get pod postgres-client -n postgres-lab -o wide
~~~

Для спрощення повторних експериментів libpq читає параметри з середовища контейнера:

| Змінна | Значення |
|---|---|
| PGHOST | postgres-primary |
| PGPORT | 5432 |
| PGCONNECT_TIMEOUT | 3 секунди |
| PGUSER | Secret postgres-credentials, ключ POSTGRES_USER |
| PGDATABASE | Той самий Secret, ключ POSTGRES_DB |
| PGPASSWORD | Той самий Secret, ключ POSTGRES_PASSWORD |

Використовуємо labadmin із початкового стенда. Це навчальне спрощення: у production застосунок повинен мати окрему роль з мінімальними привілеями, обмежений доступ до Secret і захищене підключення. PGPASSWORD у середовищі процесу теж має ризики розкриття; для production бажаний керований password file чи інший захищений спосіб передачі облікових даних. Не виводьте середовище клієнтського контейнера в лог.

Перевіримо DNS:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-client -- getent hosts postgres-primary
kubectl exec -n postgres-lab postgres-client -- getent hosts postgres-headless
~~~

У першому випадку очікуємо ClusterIP postgres-primary. У другому — IP готових endpoint Headless Service. Далі клієнт використовуватиме лише postgres-primary.

## 8. Крок 5. Підключення до Primary через Service

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-client -- psql -X -w -c "SELECT inet_server_addr() AS backend_ip, inet_server_port() AS backend_port, pg_is_in_recovery(), current_setting('transaction_read_only');"
~~~

Прапорець -X вимикає читання користувацького psqlrc, а -w забороняє інтерактивний запит пароля. PGHOST та інші параметри беруться із середовища клієнтського Pod.

Очікуємо IP postgres-0, порт 5432, recovery=false та transaction_read_only=off. inet_server_addr() повертає адресу фактичного сервера PostgreSQL, а не ClusterIP Service.

### 8.1. Запис із клієнтського Pod

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-client -- psql -X -w
~~~

~~~sql
\conninfo

CREATE TABLE IF NOT EXISTS client_probe (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    message text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO client_probe(message)
VALUES ('write through postgres-primary Service')
RETURNING *;

SELECT pg_current_wal_lsn() AS target_lsn;
\q
~~~

При цьому клієнт не використовує ім'я postgres-0. Запис потрапляє на Primary через Service.

Перевірка з окремого клієнтського Pod через той самий Service:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-client -- psql -X -w -c "SELECT * FROM client_probe ORDER BY id;"
~~~

### 8.2. Перевірка реплікації на Standby

Тільки для діагностики звернемося безпосередньо до postgres-1, перевизначивши PGHOST параметром -h:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-client -- psql -X -w -h postgres-1.postgres-headless -c "SELECT pg_is_in_recovery(), pg_last_wal_replay_lsn();"
kubectl exec -n postgres-lab postgres-client -- psql -X -w -h postgres-1.postgres-headless -c "SELECT * FROM client_probe ORDER BY id;"
~~~

Очікуємо recovery=true та запис client_probe після відтворення WAL. Якщо таблиця або рядок ще відсутні — зачекайте і повторіть: реплікація асинхронна.

Service не копіює дані на другий Pod. Запис відбувся на Primary, а PostgreSQL передав WAL по окремому реплікаційному з'єднанню.

## 9. Крок 6. Експеримент: що станеться, якщо Service не має backend

У цьому експерименті не зупиняємо жоден PostgreSQL і не виконуємо failover. Тимчасово заберемо мітку primary, щоб побачити різницю між доступністю PostgreSQL та доступністю клієнтської адреси.

![Видалення і відновлення мітки Primary](diagrams/selector-endpoints.svg)

[Відкрити схему окремо](diagrams/selector-endpoints.svg)

### 9.1. Зафіксуємо початковий стан

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get svc postgres-primary -n postgres-lab -o wide
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o wide
kubectl exec -n postgres-lab postgres-client -- psql -X -w -c "SELECT 1;"
~~~

### 9.2. Видаляємо лише мітку

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl label pod postgres-0 -n postgres-lab postgres-role-
kubectl get pods -n postgres-lab -l app=postgres-stateful,postgres-role=primary
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o wide
~~~

Дочекайтеся, поки EndpointSlice перестане містити адресу postgres-0 (повторіть останню команду). Зміна selector membership і правил dataplane асинхронна.

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get svc postgres-primary -n postgres-lab -o wide
kubectl exec -n postgres-lab postgres-client -- getent hosts postgres-primary
kubectl exec -n postgres-lab postgres-client -- psql -X -w -c "SELECT 1;"
~~~

Очікуємо:

- Service існує з тією самою ClusterIP;
- DNS Service все ще повертає ClusterIP;
- нове підключення psql через Service не працює, бо немає придатного backend (можлива відмова підключення або timeout залежно від dataplane).

Перевіримо, чи зламався сам PostgreSQL:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-client -- psql -X -w -h postgres-0.postgres-headless -c "SELECT pg_is_in_recovery(), current_setting('transaction_read_only');"
kubectl exec -n postgres-lab postgres-0 -- psql -U labadmin -d labdb -c "SELECT application_name, state FROM pg_stat_replication;"
~~~

Primary досі працює, приймає записи, а Standby продовжує отримувати WAL. Ми змінили лише маршрутизацію клієнтів.

Цей тест перевіряє **нові** TCP-з'єднання. Не робіть висновок, що видалення мітки обов'язково миттєво закриває вже встановлену сесію: наявні з'єднання можуть продовжувати працювати до розриву. Зміна selector не є fencing старого Primary.

### 9.3. Відновлення клієнтського доступу

Перед поверненням мітки ще раз переконайтеся, що postgres-0 залишається Primary (попередня команда має повернути f та off). Якщо роль змінилася або сервер недоступний, не встановлюйте мітку навмання.

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl label pod postgres-0 -n postgres-lab postgres-role=primary --overwrite
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o wide
~~~

Дочекайтеся повернення IP postgres-0. Повторіть підключення, після оновлення dataplane воно має бути успішним:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-client -- psql -X -w -c "SELECT inet_server_addr(), pg_is_in_recovery();"
kubectl exec -n postgres-lab postgres-client -- psql -X -w -c "SELECT * FROM client_probe ORDER BY id;"
~~~

ClusterIP та DNS-ім'я Service не змінилися; клієнт не потребував зміни налаштувань. Однак це не failover — роль жодного сервера не змінювалася.

## 10. Додатково: доступ із комп'ютера викладача

За потреби можна запустити port-forward:

~~~bash
# Виконуємо команди кроку та перевіряємо їхній результат.
kubectl port-forward -n postgres-lab service/postgres-primary 15432:5432
~~~

В іншому локальному терміналі, якщо встановлений psql:

~~~bash
# Підключаємося до PostgreSQL для виконання SQL-перевірок.
psql -h 127.0.0.1 -p 15432 -U labadmin -d labdb -W
~~~

Введіть лабораторний пароль Part 01. Завершіть сесію та port-forward (Ctrl+C) після перевірки.

**Важливо:** kubectl port-forward service/... вибирає конкретний Pod для тунелю, а не реалізує безперервне слідування за майбутнім Primary. Якщо вибраний Pod зникне, тунель може завершитися; його слід запустити заново. Для демонстрацій failover у Part 06–08 використовуємо postgres-client всередині кластера, а не port-forward.

## 11. Діагностика та правила безпеки

| Симптом | Перевірка |
|---|---|
| DNS не знаходить postgres-primary | Чи створено Service в потрібному namespace, CoreDNS, DNS-ім'я |
| DNS повертає ClusterIP, але psql не підключається | EndpointSlice, готовність Pod, selector, мережеві правила |
| У EndpointSlice є два готових backend | Перевірити мітки. Негайно усунути неправильне маркування після перевірки реальних ролей |
| Запит потрапив на Standby | pg_is_in_recovery(), фактичний backend_ip, мітки |
| Pod пересоздано, але Service порожній | Мітка конкретного Pod не відновилася; SQL-перевірка ролі перед повторним маркуванням |
| Помилка автентифікації | Secret, фактичний пароль ролі та pg_hba.conf |
| Рядок ще відсутній на Standby | Стан streaming, replay LSN, затримка реплікації |

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl describe svc postgres-primary -n postgres-lab
kubectl get pods -n postgres-lab -l app=postgres-stateful -L postgres-role -o wide
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o yaml
kubectl logs postgres-0 -n postgres-lab --tail=50
~~~

Kubernetes Service не є проксі, що розуміє PostgreSQL-протокол: він не аналізує SQL, не відрізняє читання від запису, не виконує повторну транзакцію і не визначає Primary. Якщо помилково позначити обидва Pod як primary, нові клієнтські з'єднання можуть потрапляти до будь-якого з них.

Також selector не захищає від прямого доступу до старого Primary через Headless Service або Pod IP. Він не замінює fencing, мережеве обмеження доступу чи захист від split-brain. Під час справжнього failover потрібно спочатку гарантувати, що старий Primary не прийматиме записи, потім обережно змінити роль Standby і лише після цього направити до нього нові клієнтські з'єднання. Це розглянемо окремо.

## 12. Підсумок та перехід до Part 06

Перевірте фінальний стан:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pods -n postgres-lab -L postgres-role -o wide
kubectl get svc postgres-primary -n postgres-lab -o wide
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-primary -o wide
kubectl exec -n postgres-lab postgres-client -- psql -X -w -c "SELECT inet_server_addr(), pg_is_in_recovery();"
~~~

Залишаємо всі ресурси для наступної частини:

- postgres-0 — Primary, postgres-role=primary;
- postgres-1 — Standby, postgres-role=standby;
- postgres-primary — ClusterIP Service із одним готовим backend postgres-0;
- postgres-headless — безпосередня ідентифікація вузлів і підключення реплікації;
- postgres-client — тестовий клієнт із PGHOST=postgres-primary;
- client_probe — тестові дані, записані через Service;
- обидва PVC та фізичний replication slot postgres_1.

У Part 06 змоделюємо відмову Primary та дослідимо стан Pod, EndpointSlice, реплікації й клієнтських підключень. У Part 07 виконаємо ручне переключення ролі та маршрутизації. Автоматизації HA поки немає.

## 13. Контрольні запитання

1. Чим ClusterIP Service відрізняється від Headless Service?
2. Як Service selector пов'язаний з EndpointSlice?
3. Чому для клієнтського Service не використали мітку statefulset.kubernetes.io/pod-name?
4. Чому Ready Pod не обов'язково є Primary?
5. Чим SQL-функція pg_is_in_recovery() відрізняється від мітки postgres-role?
6. Чому DNS відповідає, навіть коли Service не має backend?
7. Що станеться з міткою postgres-role при заміні Pod?
8. Чому зміна selector не є fencing і не переносить активні TCP-сесії?
9. Чому kubectl port-forward не підходить для демонстрації прозорого переключення клієнтів?

## 14. Документація

- [Kubernetes — Service](https://kubernetes.io/docs/concepts/services-networking/service/)
- [Kubernetes — EndpointSlices](https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/)
- [Kubernetes — Labels and Selectors](https://kubernetes.io/docs/concepts/overview/working-with-objects/labels/)
- [Kubernetes — DNS for Services and Pods](https://kubernetes.io/docs/concepts/services-networking/dns-pod-service/)
- [Kubernetes — StatefulSets](https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/)
- [Kubernetes — kubectl port-forward](https://kubernetes.io/docs/reference/kubectl/generated/kubectl_port-forward/)
- [PostgreSQL 18 — Environment Variables](https://www.postgresql.org/docs/18/libpq-envars.html)
- [PostgreSQL 18 — System Information Functions](https://www.postgresql.org/docs/18/functions-info.html)
