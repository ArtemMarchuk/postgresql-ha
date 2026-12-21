# Практична частина 02. Чому Deployment — не найкраща модель для PostgreSQL

**Курс:** Адміністрування та захист баз даних  
**Середовище:** kind · Kubernetes · PostgreSQL 18.x  
**Попередній етап:** [Part 01 — перший запуск PostgreSQL](../part01/README.md)  
**Поточний етап:** 2 із 9 — аналіз обмежень Deployment для stateful-навантаження.

---

## 1. Мета заняття

У Part 01 ми запустили один PostgreSQL через Deployment з однією реплікою та підключили до нього PVC. Це працює. Тому не слід робити хибний висновок, ніби Deployment взагалі не можна використовувати для баз даних.

Точніше формулювання:

> Deployment може керувати одним екземпляром PostgreSQL, але його модель керування не надає тих примітивів ідентичності та сховища, які потрібні для зручного керування кількома stateful-екземплярами.

У цій частині ми ще не створюємо StatefulSet. Спочатку дослідимо проблему на знайомій конфігурації, щоб потреба у StatefulSet була обґрунтованою.

### Очікувані результати

Після виконання роботи студент зможе:

1. пояснити, чому Deployment з однією реплікою може запускати PostgreSQL;
2. відрізнити керування кількістю Pod від керування ідентичністю stateful-вузлів;
3. пояснити, чому збільшення replicas не створює реплікацію PostgreSQL;
4. визначити проблему спільного PGDATA для кількох Pod;
5. пояснити зв'язок між Pod, PVC, PV та ідентичністю екземпляра;
6. обґрунтувати перехід до StatefulSet.

---

## 2. Вихідна конфігурація

У Part 01 ми створили:

~~~text
Deployment postgres-demo
  replicas: 1
       |
       v
  PostgreSQL Pod
       |
       v
  PVC postgres-data
       |
       v
  PV / local-path
~~~

Перевіримо фактичний стан:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get deployment postgres-demo -n postgres-lab
kubectl get pods -n postgres-lab -l app=postgres-demo -o wide
kubectl get pvc -n postgres-lab
kubectl get pv
~~~

Збережіть для порівняння ім'я Pod, IP-адресу Pod, ім'я PVC та вузол, на якому запущено Pod.

Подивитися деталі Deployment:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl describe deployment postgres-demo -n postgres-lab
kubectl get deployment postgres-demo -n postgres-lab -o yaml
~~~

### Важливе уточнення

Deployment не є забороненим для PostgreSQL. Для простого однореплікового навчального запуску він придатний. Проблеми починаються, коли ми намагаємося використати Deployment як механізм керування групою незалежних вузлів бази даних.

---

## 3. Проблема №1. Pod не має стабільної ідентичності

Deployment керує ReplicaSet, який створює Pod-и з іменами, що містять згенерований суфікс.

Наприклад:

~~~text
postgres-demo-6c9f8b7d6f-k4m2p
~~~

Якщо Pod видалити, Deployment створить заміну. Новий Pod матиме інше ім'я та, як правило, іншу IP-адресу.

Це нормальна поведінка для stateless-застосунку: будь-який екземпляр взаємозамінний.

Для бази даних ситуація інша. У кластері з кількох PostgreSQL-екземплярів потрібно однозначно розуміти:

- який екземпляр є першим, другим або третім учасником;
- яке постійне сховище належить конкретному екземпляру;
- до якого екземпляра потрібно повернутися після пересоздання Pod;
- який саме вузол потрібно відновити або повторно включити до реплікаційної топології.

Deployment не надає ordinal identity на кшталт postgres-0, postgres-1, postgres-2.

### Експеримент 1. Пересоздання Pod

Зафіксуйте поточні ім'я та IP:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pod -n postgres-lab -l app=postgres-demo -o wide
~~~

Видаліть Pod:

~~~bash
# Видаляємо лише вказаний лабораторний Pod для контрольованої перевірки.
kubectl delete pod -n postgres-lab -l app=postgres-demo
~~~

Дочекайтеся нового:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pods -n postgres-lab -l app=postgres-demo --watch
~~~

В іншому терміналі:

~~~bash
# Перевіряємо контекст і фактичний стан лабораторних ресурсів.
kubectl get pods -n postgres-lab -l app=postgres-demo -o wide
~~~

Порівняйте ім'я та IP старого й нового Pod.

**Спостереження:** Deployment відновив бажану кількість Pod, але не зобов'язаний зберігати ім'я або IP попереднього екземпляра.

Водночас дані не зникли, оскільки Deployment використовував окремо створений PVC postgres-data. Отже, стабільність даних забезпечує не Deployment, а прив'язка до постійного сховища.

---

## 4. Проблема №2. Deployment не створює окремий PVC для кожної репліки

Подивімося на фрагмент нашого Deployment:

~~~yaml
spec:
  replicas: 1
  template:
    spec:
      volumes:
        - name: postgres-storage
          persistentVolumeClaim:
            claimName: postgres-data
~~~

PVC вказаний безпосередньо в шаблоні Pod. Якщо збільшити replicas, нові Pod-и отримають той самий claim.

Deployment не має аналога volumeClaimTemplates, який автоматично створює окремий PVC для кожного ordinal-екземпляра.

Для PostgreSQL це принципово:

~~~text
Deployment replicas: 2
       |
       +--------------------+
       |                    |
       v                    v
    Pod A                 Pod B
       |                    |
       +---------+----------+
                 |
                 v
        PVC postgres-data
                 |
                 v
          Один PGDATA
~~~

Це не схема реплікації. Два процеси PostgreSQL не повинні одночасно використовувати один і той самий каталог даних як незалежні сервери.

PostgreSQL використовує механізми блокування каталогу даних, зокрема файл postmaster.pid, щоб не допустити запуску другого сервера поверх того самого data directory. Але покладатися на цю перевірку як на архітектуру не можна: спільний PGDATA для незалежних серверів — неправильна конфігурація.

### Не виконуйте цей експеримент на робочому Pod

Не масштабуйте поточний postgres-demo до двох реплік: обидва Pod отримали б один PVC і спробували б використовувати один каталог даних. Це не навчальна реплікація, а некоректне спільне використання data directory.

Проблему досліджуємо за YAML і моделлю ресурсів, без ризику пошкодити лабораторну базу.

---

## 5. Проблема №3. Навіть окремі Pod і диски не створюють реплікацію

Припустімо, ми вручну створили два незалежні PVC:

~~~text
Pod A  ---> PVC A ---> PGDATA A
Pod B  ---> PVC B ---> PGDATA B
~~~

Тепер кожен PostgreSQL має власний каталог даних. Це усуває проблему спільного PGDATA, але не створює узгоджений кластер бази даних.

Без налаштування PostgreSQL replication це два незалежні сервери:

- транзакція на Pod A не з'явиться автоматично на Pod B;
- Kubernetes не передає WAL між екземплярами;
- Kubernetes не визначає Primary та Standby;
- Service може розподіляти з'єднання між Pod-ами, не знаючи, де дозволений запис.

Для фізичної реплікації потрібні механізми PostgreSQL: базова копія даних, WAL, streaming replication та конфігурація standby. Це буде окремий наступний етап за нашим планом.

**Ключова відмінність:** Kubernetes керує обчислювальними та storage-ресурсами; PostgreSQL відповідає за узгодженість і передавання даних між екземплярами.

---

## 6. Проблема №4. Pod-и Deployment взаємозамінні, а вузли БД — ні

Для вебзастосунку зазвичай бажано, щоб будь-який Pod міг обробити будь-який запит. Для PostgreSQL-реплік ролі можуть відрізнятися.

~~~text
Web application:
  Pod A = Pod B = Pod C
  екземпляри взаємозамінні

PostgreSQL replication:
  postgres-0 = Primary
  postgres-1 = Standby
  postgres-2 = Standby
  ролі та стан даних мають значення
~~~

Stateful-системі потрібна передбачувана ідентичність кожного учасника. Після пересоздання Pod його логічна ідентичність має залишатися пов'язаною з відповідним сховищем.

Deployment орієнтований на бажану кількість взаємозамінних Pod. StatefulSet додає стабільні ordinal-імена, стабільну мережеву ідентичність і механізм окремого PVC для кожного Pod через volumeClaimTemplates.

---

## 7. Порівняння Deployment і StatefulSet

| Властивість | Deployment | StatefulSet |
|---|---|---|
| Основна модель | Взаємозамінні Pod | Стабільні stateful-екземпляри |
| Імена Pod | Згенеровані | Стабільні ordinal: name-0, name-1 |
| Ідентичність екземпляра | Не гарантується | Зберігається |
| Окремий PVC на Pod | Не створюється автоматично | volumeClaimTemplates |
| Порядок створення/видалення | Не є ordinal-керуванням | Підтримується |
| Стабільна мережева ідентичність | Через Service, але не per-ordinal | Через Headless Service та DNS Pod |
| PostgreSQL replication | Не налаштовує | Не налаштовує |
| Автоматичний failover PostgreSQL | Не виконує | Не виконує |

Важливо: StatefulSet не є PostgreSQL operator і не замінює Patroni. Він вирішує Kubernetes-рівень ідентичності та життєвого циклу Pod і сховищ, але не визначає роль Primary, не виконує promotion і не керує реплікацією.

---

## 8. Чому не можна просто використати StatefulSet і вважати задачу HA вирішеною

StatefulSet забезпечує кращу модель розгортання stateful-екземплярів, але не знає, чи готовий PostgreSQL приймати записи, чи є він Primary, чи відстає Standby та чи можна виконати promotion.

Наприклад, StatefulSet із трьома репліками створить три Pod-и та три PVC, але без спеціальної конфігурації PostgreSQL це можуть бути три незалежні порожні сервери.

~~~text
StatefulSet
  postgres-0 ---> PVC-0 ---> PostgreSQL instance 0
  postgres-1 ---> PVC-1 ---> PostgreSQL instance 1
  postgres-2 ---> PVC-2 ---> PostgreSQL instance 2

Kubernetes створив три екземпляри.
PostgreSQL ще не знає, що вони мають бути кластером.
~~~

Отже, StatefulSet потрібен для правильної організації stateful-екземплярів, але реплікацію ми налаштовуватимемо окремо.

---

## 9. Контрольні запитання

1. Чи можна запустити один PostgreSQL через Deployment? За яких умов?
2. Чому Deployment із двома репліками та одним PVC — неправильна конфігурація?
3. Чому ReadWriteOnce не означає «один Pod»?
4. Що таке ordinal identity і навіщо вона PostgreSQL?
5. Чим відрізняється окремий PVC від реплікації даних?
6. Чому три PostgreSQL Pod-и не означають три репліки однієї бази?
7. Які задачі StatefulSet вирішує, а які залишає PostgreSQL?
8. Чому StatefulSet сам по собі не забезпечує HA?

### Очікуваний підсумок

Deployment не є абсолютно непридатним для баз даних. Він може керувати одним екземпляром PostgreSQL, як ми побачили в Part 01. Однак він не надає зручної моделі стабільної ідентичності та окремого постійного сховища для кожного stateful-екземпляра. Спроба масштабувати такий Deployment без зміни storage-моделі не створює реплікацію і може призвести до конфлікту доступу до одного каталогу даних.

---

## 10. Перехід до Part 03

Тепер проблема сформульована. У наступній частині ми замінимо Deployment на StatefulSet і побудуємо конфігурацію з двома незалежними PostgreSQL-екземплярами.

У Part 03 з'являться:

- Headless Service;
- StatefulSet;
- volumeClaimTemplates;
- окремий PVC для кожного Pod;
- перевірка стабільності імені Pod;
- перевірка збереження прив'язки Pod до свого PVC після пересоздання.

**На цьому наступному етапі ми ще не налаштовуємо фізичну реплікацію.** Спочатку навчимося правильно створювати та зберігати stateful-екземпляри.

---

## 11. Документація

- [Kubernetes — Deployments](https://kubernetes.io/docs/concepts/workloads/controllers/deployment/)
- [Kubernetes — StatefulSets](https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/)
- [Kubernetes — Persistent Volumes: Access Modes](https://kubernetes.io/docs/concepts/storage/persistent-volumes/#access-modes)
- [Kubernetes — Headless Services](https://kubernetes.io/docs/concepts/services-networking/service/#headless-services)
- [PostgreSQL 18 — Database File Layout](https://www.postgresql.org/docs/18/storage-file-layout.html)
- [PostgreSQL 18 — The Lock File](https://www.postgresql.org/docs/18/runtime-config-locks.html)
