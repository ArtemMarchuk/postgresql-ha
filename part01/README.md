# Практична робота 01. PostgreSQL у Kubernetes

Мета: розгорнути один PostgreSQL 18 звичайними Kubernetes-ресурсами, підключити PVC, надати доступ через Service та перевірити збереження даних після пересоздання Pod. Це базовий етап, не HA.

## Теорія

Kubernetes керує Pod, Node, Volume і Service, але не розуміє ролі PostgreSQL Primary/Standby, не передає WAL і не виконує promotion. Це відповідальність PostgreSQL та HA-рівня, який додамо пізніше.

| Об'єкт | Роль |
|---|---|
| Pod | Запускає контейнер PostgreSQL |
| Deployment | Підтримує бажану кількість Pod |
| PVC / PV | Відокремлюють дані від життєвого циклу Pod |
| StorageClass | Описує provisioner сховища |
| Service | Надає стабільну мережеву адресу |

PostgreSQL зберігає файли у PGDATA. Каталог має бути змонтований на volume з PVC. Для PostgreSQL 18 у цій роботі явно задано PGDATA=/var/lib/postgresql/18/docker. У kind local-path-provisioner створює локальний каталог на kind-node: це не distributed storage, не backup і не захист від втрати вузла.

## Підготовка

Потрібні Docker, kubectl і kind. Усі команди виконуйте з кореня репозиторію.

```bash
# Створюємо окремий kind-кластер з одним control-plane і двома worker.
kind create cluster --config part01/kind-cluster.yaml

# Переконуємося, що наступні команди підуть саме до навчального кластера.
kubectl config current-context
kubectl get nodes -o wide
```

Очікуваний context — `kind-pg-ha-lab`. Не продовжуйте, якщо context відрізняється. Встановіть зафіксовану версію local-path provisioner:

```bash
# Застосовуємо офіційний manifest provisioner для локальних навчальних PV.
kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.39/deploy/local-path-storage.yaml

# Обмежено очікуємо завершення rollout замість нескінченного watch.
kubectl -n local-path-storage rollout status deployment/local-path-provisioner --timeout=180s
```

Сучасний kind може вже створити `local-path` під час bootstrap. Повторне `apply` є ідемпотентним, але може короткочасно оновити Deployment provisioner; дочекайтеся успішного rollout.

## Розгортання

Застосуйте по черзі:

```bash
# Створюємо namespace, лабораторний Secret, PVC, Deployment і Service.
kubectl apply -f part01/manifests/00-namespace.yaml
kubectl apply -f part01/manifests/01-secret.yaml
kubectl apply -f part01/manifests/02-pvc.yaml
kubectl apply -f part01/manifests/03-deployment.yaml
kubectl apply -f part01/manifests/04-service.yaml

# Чекаємо готовності PostgreSQL і перевіряємо Pod, сховище та Service.
kubectl rollout status deployment/postgres-demo -n postgres-lab --timeout=300s
kubectl get pods,pvc,svc -n postgres-lab -o wide
kubectl get pv
```

## Підключення

У першому терміналі запустіть port-forward і залиште процес активним:

```bash
# Прокидаємо локальний порт 5432 до PostgreSQL Service; Ctrl+C завершує команду.
kubectl port-forward -n postgres-lab service/postgres-demo 5432:5432
```

У другому терміналі з кореня репозиторію:

```bash
# Підключаємо локальний psql до PostgreSQL через port-forward.
psql -h 127.0.0.1 -p 5432 -U labadmin -d labdb -W
```

Створіть тестові дані:

```sql
CREATE TABLE lab_probe (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, message text NOT NULL);
INSERT INTO lab_probe(message) VALUES ('first row'), ('persistent volume test');
SELECT * FROM lab_probe;
```

Завершіть port-forward, видаліть тільки Pod і дочекайтеся готової заміни:

```bash
# Моделюємо заміну Pod, не видаляючи Deployment або PVC.
kubectl delete pod -n postgres-lab -l app=postgres-demo

# Перевіряємо, що Deployment створив готовий Pod у межах таймауту.
kubectl rollout status deployment/postgres-demo -n postgres-lab --timeout=180s
kubectl get pods -n postgres-lab -l app=postgres-demo -o wide
```

Після повторного запуску port-forward і підключення виконайте `SELECT * FROM lab_probe;` — рядки мають зберегтися, оскільки новий Pod підключив той самий PVC.

Цей експеримент доводить переживання заміни Pod, але не стійкість до втрати kind-node, не наявність backup, реплікації чи автоматичного failover.

## Важливі параметри

- `replicas: 1` — один PostgreSQL; збільшення до 2 не створює replication.
- `strategy: Recreate` — старий Pod зупиняється перед новим; це не HA, буде перерва доступності.
- `startupProbe` дає час на запуск; `readinessProbe` керує допуском трафіку; `livenessProbe` перевіряє базову доступність.
- `pg_isready` не перевіряє цілісність даних або роль Primary.
- Secret у прикладі містить лише лабораторний пароль.

## Контрольні запитання

1. Чим Pod відрізняється від Deployment?
2. Чому дані пережили видалення Pod?
3. Чим PVC відрізняється від PV?
4. Чому local-path не є distributed storage?
5. Чому Service не визначає Primary?
6. Чому `replicas: 2` не створює PostgreSQL replication?
7. Чому `Recreate` не забезпечує High Availability?

## Схеми

- [Загальна архітектура](diagrams/postgresql-k8s-step01.svg)
- [Життєвий цикл Pod і PVC](diagrams/pod-pvc-lifecycle.svg)

## Документація

- [kind Quick Start](https://kind.sigs.k8s.io/docs/user/quick-start/)
- [Kubernetes Deployments](https://kubernetes.io/docs/concepts/workloads/controllers/deployment/)
- [Kubernetes Persistent Volumes](https://kubernetes.io/docs/concepts/storage/persistent-volumes/)
- [Kubernetes Services](https://kubernetes.io/docs/concepts/services-networking/service/)
- [PostgreSQL 18](https://www.postgresql.org/docs/18/)
