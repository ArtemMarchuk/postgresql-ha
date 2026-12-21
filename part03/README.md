# Практична частина 03. StatefulSet та постійне сховище PostgreSQL

**Курс:** Адміністрування та захист баз даних  
**Середовище:** kind · Kubernetes · PostgreSQL 18.x  
**Попередній етап:** [Part 02 — обмеження Deployment](../part02/README.md)  
**Поточний етап:** 3 із 9 — організація stateful-екземплярів.

## 1. Мета заняття

Створимо два PostgreSQL-екземпляри з передбачуваними іменами, власними постійними томами та стабільними DNS-іменами. Перевіримо, що після видалення Pod StatefulSet створює новий Pod із тим самим логічним іменем і підключає до нього попередній том.

**На цьому етапі це два незалежні сервери PostgreSQL.** Немає Primary/Standby-топології, передавання WAL або автоматичного failover. Реплікацію додамо в Part 04.

## 2. Архітектура

![StatefulSet, Headless Service та окремі PVC](diagrams/statefulset-architecture.svg)

[Відкрити схему окремо](diagrams/statefulset-architecture.svg)

| Ресурс | Призначення |
|---|---|
| StatefulSet postgres | Керує двома Pod із ordinal-іменами postgres-0 та postgres-1 |
| Headless Service postgres-headless | Забезпечує DNS-виявлення окремих Pod |
| PVC data-postgres-0 | Запит на постійне сховище для postgres-0 |
| PVC data-postgres-1 | Запит на постійне сховище для postgres-1 |
| PV | Представляє виділене сховище, пов'язане з відповідним PVC |
| StorageClass local-path | Динамічне створення локального сховища на kind-node |
| Secret postgres-credentials | Початкові облікові дані для обох незалежних серверів |

### 2.1. Ідентичність StatefulSet

StatefulSet керує Pod на основі одного шаблону, але кожному Pod присвоює окремий порядковий номер (ordinal). Для двох екземплярів це postgres-0 і postgres-1. 

Логічна ідентичність складається з порядкового номера, передбачуваного імені, мережевого DNS-імені та асоційованого сховища. При заміні Pod його UID зміниться, IP-адреса може змінитися, але StatefulSet відновить те саме ім'я та зв'язок з PVC.

### 2.2. Headless Service

Звичайний ClusterIP Service має віртуальну IP-адресу й направляє з'єднання до придатних backend Pod. Headless Service має clusterIP: None: Kubernetes не створює для нього віртуальну IP-адресу. DNS повертає адреси окремих готових endpoint, а не єдину VIP.

Для StatefulSet із serviceName: postgres-headless і стандартним доменом kind cluster.local доступні індивідуальні DNS-імена:

~~~text
postgres-0.postgres-headless.postgres-lab.svc.cluster.local
postgres-1.postgres-headless.postgres-lab.svc.cluster.local
~~~

У межах namespace postgres-lab можна використовувати коротші імена: postgres-0.postgres-headless і postgres-1.postgres-headless.

Звернення до самого імені postgres-headless може повернути адреси обох Pod. Це не механізм визначення Primary. Для експериментів підключаємося до конкретного екземпляра. Не використовуємо цей Service як єдину кінцеву точку запису для застосунку.

### 2.3. Сховище окремого екземпляра

У Deployment із Part 01 claimName був однаковим для всіх Pod шаблону. У StatefulSet замість цього застосовуємо volumeClaimTemplates.

~~~yaml
volumeClaimTemplates:
  - metadata:
      name: data
    spec:
      accessModes:
        - ReadWriteOnce
      storageClassName: local-path
      resources:
        requests:
          storage: 2Gi
~~~

Контролер формує імена PVC за шаблоном:

~~~text
<ім'я шаблону>-<ім'я StatefulSet>-<ordinal>

data-postgres-0
data-postgres-1
~~~

Кожен Pod отримує окремий PVC. Provisioner створює PV, а Kubernetes пов'язує PVC з відповідним PV.

ReadWriteOnce (RWO) означає можливість монтування тому для читання та запису з одного вузла, а не гарантію доступу лише одного Pod. Ізоляцію каталогів даних тут забезпечує саме створення двох окремих PVC.

Для PostgreSQL 18 монтуємо весь /var/lib/postgresql, а PGDATA явно задаємо як /var/lib/postgresql/18/docker. Під час першого запуску на порожньому томі контейнер ініціалізує новий каталог даних. Після заміни Pod на тому вже існує база, тому повторної ініціалізації немає. Значення POSTGRES_USER, POSTGRES_PASSWORD і POSTGRES_DB використовуються образом для початкової ініціалізації; зміна Secret не є способом змінити пароль у вже створеній базі.

**Обмеження kind:** local-path створює сховище на файловій системі конкретного kind-node. Дані не копіюються на інші вузли. Запит 2Gi не слід вважати гарантовано примусовою квотою локального каталогу. Втрата вузла або видалення кластера може призвести до втрати даних. Збереження PVC не є резервним копіюванням.

## 3. Підготовка стенда

Усі команди виконуємо з кореня репозиторію. Використовуємо кластер pg-ha-lab і namespace postgres-lab з Part 01. Для цієї частини потрібні два доступні worker-вузли.

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl config current-context
kubectl get nodes -o wide
kubectl get storageclass local-path
kubectl get secret postgres-credentials -n postgres-lab
kubectl get deployment,pod,pvc -n postgres-lab
~~~

Очікуємо контекст kind-pg-ha-lab, два готові worker-вузли, StorageClass local-path і Secret postgres-credentials. Якщо попередня частина не виконана, спочатку пройдіть [Part 01](../part01/README.md).

Щоб не змішувати старий екземпляр із новими, зупинимо Deployment, але не видалятимемо його PVC. Якщо відкрите підключення port-forward до postgres-demo, завершіть його (Ctrl+C).

~~~bash
# Контрольовано змінюємо кількість Pod у лабораторному namespace.
kubectl scale deployment postgres-demo -n postgres-lab --replicas=0
kubectl get pods -n postgres-lab -l app=postgres-demo -w
~~~

Дочекайтеся видалення старого Pod і завершіть watch (Ctrl+C).

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pvc postgres-data -n postgres-lab
~~~

Старий PVC postgres-data має залишитися у стані Bound. Його вміст не переноситься автоматично до нових екземплярів. Нові PVC матимуть власні каталоги даних; старі дані Part 01 залишаються окремо.

## 4. Крок 1. Створення Headless Service

Відкрийте [маніфест 01-headless-service.yaml](manifests/01-headless-service.yaml).

~~~bash
# Застосовуємо маніфести цього кроку до лабораторного кластера.
kubectl apply -f part03/manifests/01-headless-service.yaml
kubectl get svc postgres-headless -n postgres-lab
~~~

Очікуваний фрагмент:

~~~text
NAME                TYPE        CLUSTER-IP   PORT(S)
postgres-headless   ClusterIP   None         5432/TCP
~~~

Тип ресурсу залишається ClusterIP, але значення CLUSTER-IP є None. Service має selector app=postgres-stateful, тому старий postgres-demo не потрапляє до його endpoint.

На цьому етапі endpoint ще немає, оскільки відповідні Pod не створені.

## 5. Крок 2. Створення StatefulSet

Відкрийте [маніфест 02-statefulset.yaml](manifests/02-statefulset.yaml).

### Параметри, на які варто звернути увагу

| Параметр | Що робить |
|---|---|
| serviceName: postgres-headless | Зв'язує мережеву ідентичність Pod з Headless Service |
| replicas: 2 | Задає бажану кількість Pod, а не кількість реплік даних PostgreSQL |
| podManagementPolicy: OrderedReady | Під час початкового розгортання postgres-1 створюється після готовності postgres-0 |
| podAntiAffinity | Забороняє розміщувати обидва Pod з відповідною міткою на одному hostname під час scheduling |
| volumeClaimTemplates | Створює окремий PVC на кожен ordinal |
| persistentVolumeClaimRetentionPolicy | Retain зберігає PVC після масштабування вниз і видалення StatefulSet |
| startupProbe | Дає серверу час завершити запуск перед застосуванням readinessProbe |
| readinessProbe | Перевіряє, чи PostgreSQL приймає з'єднання через TCP; не визначає його роль |
| terminationGracePeriodSeconds: 60 | Дає контейнеру час на штатне завершення перед примусовою зупинкою |

Політика Retain явно вказана для навчання (це також типова поведінка StatefulSet). Поле стабільне починаючи з Kubernetes 1.32; використовуйте сучасний kind. 

Перевірка pg_isready використовує TCP на 127.0.0.1: це дозволяє уникнути передчасної готовності під час початкової ініціалізації, коли образ тимчасово запускає сервер лише через Unix socket. LivenessProbe тут навмисно не додано, щоб не перезапускати PostgreSQL через короткочасну недоступність під час відновлення. Вихід основного процесу і так призведе до перезапуску контейнера за політикою Pod.

~~~bash
# Застосовуємо маніфести цього кроку до лабораторного кластера.
kubectl apply -f part03/manifests/02-statefulset.yaml
kubectl rollout status statefulset/postgres -n postgres-lab --timeout=300s
kubectl get statefulset postgres -n postgres-lab
kubectl get pods -n postgres-lab -l app=postgres-stateful -o wide
~~~

Очікуваний результат (вузли можуть бути призначені у зворотному порядку):

~~~text
NAME         READY   STATUS    NODE
postgres-0   1/1     Running   pg-ha-lab-worker
postgres-1   1/1     Running   pg-ha-lab-worker2
~~~

Pod-и розміщуються на різних worker-вузлах завдяки обов'язковій podAntiAffinity. Це зменшує залежність від одного worker, але ще не забезпечує HA: кожен сервер має власні нерепліковані дані, а обидва kind-node існують на одному фізичному хості.

## 6. Крок 3. Дослідження PVC та PV

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pvc -n postgres-lab
kubectl get pv
kubectl describe pvc data-postgres-0 -n postgres-lab
kubectl describe pvc data-postgres-1 -n postgres-lab
~~~

Приклад (ідентифікатори PV скорочені):

~~~text
NAME              STATUS   VOLUME        CAPACITY   ACCESS MODES
data-postgres-0   Bound    pvc-aaa...    2Gi        RWO
data-postgres-1   Bound    pvc-bbb...    2Gi        RWO
postgres-data     Bound    pvc-ccc...    2Gi        RWO
~~~

Переконайтеся, що Pod справді використовує відповідний claim:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pod postgres-0 -n postgres-lab -o jsonpath='{.spec.volumes[?(@.name=="data")].persistentVolumeClaim.claimName}'
kubectl get pod postgres-1 -n postgres-lab -o jsonpath='{.spec.volumes[?(@.name=="data")].persistentVolumeClaim.claimName}'
~~~

Очікуємо data-postgres-0 та data-postgres-1 відповідно.

У виводі kubectl get pv знайдіть PV для кожного claim. Виконайте kubectl describe pv з його фактичним іменем. Зверніть увагу на Claim, Node Affinity, Reclaim Policy та Source. Provisioner local-path прив'язує локальний том до відповідного вузла.

StorageClass зазвичай використовує WaitForFirstConsumer: створення та прив'язка тома враховують рішення про розміщення Pod. Перевірте:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get storageclass local-path -o yaml
~~~

Не плутайте політику збереження PVC StatefulSet з reclaimPolicy самого PV. Навіть якщо StatefulSet зберігає PVC, ручне видалення PVC може призвести до видалення PV і фізичних даних за політикою Delete.

## 7. Крок 4. Перевірка DNS та мережевого доступу

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get endpointslice -n postgres-lab -l kubernetes.io/service-name=postgres-headless -o wide
kubectl exec -n postgres-lab postgres-0 -- getent hosts postgres-1.postgres-headless
kubectl exec -n postgres-lab postgres-1 -- getent hosts postgres-0.postgres-headless
~~~

Очікуємо адреси відповідних Pod. Якщо DNS не з'явився відразу, повторіть перевірку через кілька секунд: DNS записи можуть кешуватися.

Перевіримо TCP-підключення до конкретного сусіднього екземпляра:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-0 -- psql -h postgres-1.postgres-headless -U labadmin -d labdb -W
~~~

Введіть лабораторний пароль із Part 01: lab-only-change-me.

~~~sql
SELECT inet_server_addr(), inet_server_port(), pg_is_in_recovery();
\q
~~~

Адреса у результаті повинна відповідати Pod postgres-1; pg_is_in_recovery поверне false (f). Це віддалений сервер PostgreSQL, а не локальний процес Pod postgres-0.

## 8. Крок 5. Доведемо, що сервери незалежні

Підключимося локально до першої бази:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-0 -- psql -U labadmin -d labdb
~~~

~~~sql
CREATE TABLE IF NOT EXISTS stateful_probe (
    id integer PRIMARY KEY,
    message text NOT NULL
);

INSERT INTO stateful_probe VALUES (1, 'data from postgres-0')
ON CONFLICT (id) DO UPDATE SET message = EXCLUDED.message;

SELECT * FROM stateful_probe;
SELECT pg_is_in_recovery();
SELECT system_identifier FROM pg_control_system();
\q
~~~

Тепер підключимося до другого PostgreSQL:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -it -n postgres-lab postgres-1 -- psql -U labadmin -d labdb
~~~

~~~sql
SELECT to_regclass('public.stateful_probe');
SELECT pg_is_in_recovery();
SELECT system_identifier FROM pg_control_system();
~~~

На першому виконанні to_regclass поверне NULL: таблиця з postgres-0 не з'явилася у postgres-1. Обидва сервери повертають false для pg_is_in_recovery, а їхні system_identifier відрізняються, оскільки виконано незалежні ініціалізації PostgreSQL.

Створимо на другому сервері таку саму таблицю, але з іншим рядком:

~~~sql
CREATE TABLE IF NOT EXISTS stateful_probe (
    id integer PRIMARY KEY,
    message text NOT NULL
);

INSERT INTO stateful_probe VALUES (1, 'data from postgres-1')
ON CONFLICT (id) DO UPDATE SET message = EXCLUDED.message;

SELECT * FROM stateful_probe;
\q
~~~

Порівняйте результати:

~~~bash
# Виконуємо команду в цільовому Pod і перевіряємо результат.
kubectl exec -n postgres-lab postgres-0 -- psql -U labadmin -d labdb -c "SELECT * FROM stateful_probe;"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT * FROM stateful_probe;"
~~~

| Екземпляр | id | message |
|---|---:|---|
| postgres-0 | 1 | data from postgres-0 |
| postgres-1 | 1 | data from postgres-1 |

Маємо два різні стани бази. StatefulSet не синхронізує SQL-транзакції і не передає WAL.

## 9. Крок 6. Пересоздання Pod зі збереженням даних

![Заміна Pod зі збереженням PVC](diagrams/pod-replacement.svg)

[Відкрити схему окремо](diagrams/pod-replacement.svg)

Зафіксуйте ім'я, UID, IP Pod, вузол, ім'я PVC та PV:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pod postgres-1 -n postgres-lab -o custom-columns=NAME:.metadata.name,UID:.metadata.uid,IP:.status.podIP,NODE:.spec.nodeName
kubectl get pvc data-postgres-1 -n postgres-lab -o custom-columns=NAME:.metadata.name,UID:.metadata.uid,PV:.spec.volumeName
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT system_identifier FROM pg_control_system();"
~~~

Видаліть тільки Pod postgres-1 (не PVC). Не використовуйте --force.

~~~bash
# Видаляємо лише вказаний лабораторний Pod для контрольованої перевірки.
kubectl delete pod postgres-1 -n postgres-lab
kubectl get pods -n postgres-lab -l app=postgres-stateful -w
~~~

Дочекайтеся, поки новий postgres-1 досягне 1/1 Running, потім завершіть watch (Ctrl+C).

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pod postgres-1 -n postgres-lab -o custom-columns=NAME:.metadata.name,UID:.metadata.uid,IP:.status.podIP,NODE:.spec.nodeName
kubectl get pvc data-postgres-1 -n postgres-lab -o custom-columns=NAME:.metadata.name,UID:.metadata.uid,PV:.spec.volumeName
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT * FROM stateful_probe;"
kubectl exec -n postgres-lab postgres-1 -- psql -U labadmin -d labdb -c "SELECT system_identifier FROM pg_control_system();"
kubectl exec -n postgres-lab postgres-0 -- getent hosts postgres-1.postgres-headless
~~~

Порівняйте зі значеннями до видалення.

| Властивість | Очікуваний результат |
|---|---|
| Ім'я Pod | postgres-1 — те саме |
| UID Pod | Новий |
| IP Pod | Може змінитися |
| DNS-ім'я | Те саме; після оновлення DNS вказує на новий Pod |
| PVC, UID PVC, PV | Ті самі |
| Вузол | Той самий за умови локального PV та доступності відповідного вузла |
| PostgreSQL system_identifier | Той самий |
| Рядок таблиці | data from postgres-1 |

Важливо: це відновлення Pod на тому самому сховищі, а не відновлення PostgreSQL на іншому сервері. Поки Pod відсутній, його база недоступна. Другий незалежний екземпляр не підхоплює цю базу.

## 10. Діагностика

| Симптом | Що перевірити |
|---|---|
| postgres-1 Pending | Два Ready worker-вузли, ресурси, podAntiAffinity, події scheduler |
| PVC Pending | StorageClass local-path, provisioner, WaitForFirstConsumer, події Pod/PVC |
| Pod не переходить у Ready | Логи PostgreSQL, startupProbe/readinessProbe, права доступу до тому |
| DNS не знаходить Pod | Готовність Pod, selector Service, EndpointSlice, DNS-кеш |
| Таблиця зникла | Чи той PVC підключено, чи не було його видалено, чи вибрано потрібний PostgreSQL |

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl describe pod postgres-1 -n postgres-lab
kubectl describe pvc data-postgres-1 -n postgres-lab
kubectl logs postgres-1 -n postgres-lab
kubectl get events -n postgres-lab --sort-by=.metadata.creationTimestamp
kubectl -n local-path-storage logs deployment/local-path-provisioner --tail=50
~~~

## 11. Підсумок і перехід до Part 04

На завершення залиште StatefulSet postgres з двома готовими Pod та обидва PVC. Deployment postgres-demo залишається масштабованим до нуля, старий PVC не видалено.

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get statefulset,pods,pvc,svc -n postgres-lab -o wide
~~~

Не видаляйте namespace, PVC або kind-кластер перед наступною частиною.

У Part 04 оберемо postgres-0 як початковий Primary і підготуємо postgres-1 як Standby з фізичної базової копії Primary. Для цього потрібно буде окремо й контрольовано замінити незалежний каталог даних другого сервера; поточні тестові дані postgres-1 є навчальними і не мають цінності для реплікації. Сам StatefulSet не призначає цих ролей.

Якщо потрібно тимчасово повернутися до Part 01, спочатку зупиніть StatefulSet і дочекайтеся завершення обох Pod:

~~~bash
# Контрольовано змінюємо кількість Pod у лабораторному namespace.
kubectl scale statefulset postgres -n postgres-lab --replicas=0
kubectl get pods -n postgres-lab -l app=postgres-stateful -w
~~~

Після завершення watch (Ctrl+C):

~~~bash
# Контрольовано змінюємо кількість Pod у лабораторному namespace.
kubectl scale deployment postgres-demo -n postgres-lab --replicas=1
kubectl rollout status deployment/postgres-demo -n postgres-lab
~~~

PVC обох конфігурацій збережуться. Для Part 04 поверніться до конфігурації Part 03 (postgres-demo: 0, postgres: 2).

## 12. Контрольні запитання

1. Що зберігається, а що змінюється при заміні StatefulSet Pod?
2. Чому Headless Service не має ClusterIP і для чого потрібні індивідуальні DNS-імена?
3. Як volumeClaimTemplates формує імена PVC?
4. Чому RWO не є гарантією доступу одного Pod?
5. Чому дві незалежні ініціалізації мають різні system_identifier?
6. Чому дві готові репліки StatefulSet не утворюють HA PostgreSQL?
7. Що станеться з локальним PV, якщо його вузол стане недоступним?
8. Чим збереження PVC при видаленні Pod відрізняється від резервної копії?
9. Який механізм має забезпечити узгодженість даних у наступній частині?

## 13. Документація

- [Kubernetes — StatefulSets](https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/)
- [Kubernetes — Headless Services](https://kubernetes.io/docs/concepts/services-networking/service/#headless-services)
- [Kubernetes — DNS for Services and Pods](https://kubernetes.io/docs/concepts/services-networking/dns-pod-service/)
- [Kubernetes — Persistent Volumes](https://kubernetes.io/docs/concepts/storage/persistent-volumes/)
- [Kubernetes — Storage Classes](https://kubernetes.io/docs/concepts/storage/storage-classes/)
- [Local Path Provisioner](https://github.com/rancher/local-path-provisioner)
- [Official PostgreSQL Docker image](https://hub.docker.com/_/postgres)
- [PostgreSQL 18 — System Information Functions](https://www.postgresql.org/docs/18/functions-info.html)
- [PostgreSQL 18 — pg_isready](https://www.postgresql.org/docs/18/app-pg-isready.html)
