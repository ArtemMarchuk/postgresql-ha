# PostgreSQL High Availability у Kubernetes

Навчальний стенд із дев'яти послідовних практичних частин для дослідження PostgreSQL у Kubernetes: від одного екземпляра та постійного сховища до потокової реплікації, ручного failover і автоматизації за допомогою Patroni.

**Середовище:** kind, Kubernetes, PostgreSQL 18.x. Частина 09 використовує PostgreSQL 18.7 і Patroni 4.1.6.

## Навігація за частинами

| Частина | Тема |
|---|---|
| [01](part01/README.md) | PostgreSQL у Kubernetes: Deployment, PVC і Service |
| [02](part02/README.md) | Обмеження Deployment для stateful-навантажень |
| [03](part03/README.md) | StatefulSet, постійне сховище та ідентичність Pod |
| [04](part04/README.md) | Фізична потокова реплікація PostgreSQL |
| [05](part05/README.md) | Доступ до поточного Primary через Kubernetes Service |
| [06](part06/README.md) | Моделювання відмови Primary |
| [07](part07/README.md) | Ручний failover PostgreSQL |
| [08](part08/README.md) | Перевірка даних і поведінки клієнтів після failover |
| [09](part09/README.md) | Patroni та автоматизація HA PostgreSQL у Kubernetes |

## Послідовність проходження

**Частини 01–03:** базове розгортання PostgreSQL, обмеження Deployment, StatefulSet та PVC.

**Частини 04–05:** налаштування фізичної реплікації та стабільного клієнтського Service для Primary.

**Частини 06–08:** моделювання відмови, ручне переключення та перевірка роботи клієнтів і збереження даних.

**Частина 09:** окремий kind-кластер з Patroni; координація через Kubernetes API (DCS) та демонстрація автоматичного failover.

> Частини 01–08 формують послідовний ручний стенд `pg-ha-lab`. Частина 09 використовує окремий кластер `pg-patroni-lab`. Команди розгортання, перевірки та обмеження експериментів наведено в README відповідної частини.
