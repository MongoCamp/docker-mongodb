# mongocamp/mongodb:7.0.50

![Docker Pulls](https://img.shields.io/docker/pulls/mongocamp/mongodb) ![Docker Image Size with architecture (latest by date/latest semver)](https://img.shields.io/docker/image-size/mongocamp/mongodb?sort=semver) ![Docker Image Version (latest semver)](https://img.shields.io/docker/v/mongocamp/mongodb?sort=semver)


- [Introduction](#introduction)
    - [Contributing](#contributing)
    - [Issues](#issues)
- [Getting started](#getting-started)
    - [Installation](#installation)
    - [Quickstart](#quickstart)
    - [Persistence](#persistence)
    - [Environment Variables](#environment-variables)

# Introduction
Git-Repository to build [Docker](https://www.docker.com/) containerimage for [MongoDB](https://www.mongodb.org/).

## Contributing
If you find this image helpfull, so you can see here how you can help:

- Send a pull request with your features and bug fixes
- Help users resolve their [issues](https://github.com/MongoCamp/docker-mongodb/issues).

## Issues
Before reporting your issue please try updating Docker to the latest version and check if it resolves the issue. Refer to the
Docker [installation guide](https://docs.docker.com/installation) for instructions.

If that recommendations do not help then [report your issue](../../issues/new) along with the following information:

- Output of the `docker version` and `docker info` commands
- The `docker run` command or `docker-compose.yml` used to start the image. Mask out the sensitive bits.

# Getting started

## Installation
Automated builds of the image are available on
[Dockerhub](https://hub.docker.com/r/mongocamp/mongodb/)

```bash
docker pull mongocamp/mongodb:7.0.50
```

Alternatively you can build the image yourself.

```bash
docker build . --tag 'mongocamp/mongodb:dev';
```

## Tags

| Tag                      | Content                                                      |
|:-------------------------|:-------------------------------------------------------------|
| `8.3.18` (full version)  | exactly this MongoDB version                                 |
| `8.3` (major and minor)  | latest patch release of this version, recommended            |
| `latest`                 | newest MongoDB version, can switch to a new major version    |

> **Tags with only a major version (`5`, `6`, `7`, `8`, `9`) are deprecated.** They are no longer updated and will be deleted from Docker Hub on **March 31, 2027**. Please switch to a tag with major and minor version, e.g. `8.0` instead of `8`.
>
> Several versions of a major release are maintained side by side, so a tag like `8` could jump from 8.0 to 8.3 with a simple `docker pull`. MongoDB does not support skipping versions on an update of existing data.

## Quickstart

Start MongoDB using:

```bash
docker run --publish 27017:27017 mongocamp/mongodb:7.0.50
```

*Alternatively, you can use the sample [docker-compose.yml](docker-compose.yml) file to start the container using [Docker Compose](https://docs.docker.com/compose/)*

## Persistence

For MongoDB to persist the state of the container across shutdown and startup, you should mount a volume at the data directory. The container image use by default `/var/lib/mongodb`.
You can cange the data directory with the [Docker Environment Variable](https://docs.docker.com/compose/environment-variables/) `MONGO_DATA_DIR`.

> The [Quickstart](#quickstart) and [docker-compose.yml Sample](docker-compose.yml) command or the [Quickstart bash command](#Quickstart) already mounts a volume for persistence.

### Update from 8.2 or older to 8.3 or newer

Images up to 8.2 run as `root`, 8.3 and newer run as user `mongodb`. Existing data has to be handed over once, otherwise the container stops with a permission error. Stop the old container, make a backup and run (with your volume or directory and the new version):

```bash
docker run --rm --user root --entrypoint chown --volume <your-volume>:/var/lib/mongodb mongocamp/mongodb:<new-version> -R mongodb /var/lib/mongodb
```

## Environment Variables

| Variable                       | Default Value        | Informations                                                                                                                                                                                                                                       |
|:-------------------------------|:---------------------|:---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| MONGO_DATA_DIR                 | /var/lib/mongodb     |                                                                                                                                                                                                                                                    |
| MONGO_ROOT_USERNAME            | root                 |                                                                                                                                                                                                                                                    |
| MONGO_PORT                     | 27017                | Specifies the TCP port on which the MongoDB listens |
| MONGO_BOOTSTRAP_PORT           | `MONGO_PORT` + 1     | Port of the temporary instance (localhost only) that prepares the data during startup. Change it if the port is in use, e.g. with `network_mode: host`. |
| MONGO_ROOT_PWD                 | NONE                 | If the param not equal `NONE` or "" the MongoDB [authorization](https://docs.mongodb.com/manual/reference/program/mongod/#cmdoption-mongod-auth) will be enabled. The password of `MONGO_ROOT_USERNAME` is set to this value on every container start, see [Root user and password](#root-user-and-password). |
| MONGO_LOG                      | STDOUT               | Enable Loging to [LogPath](https://docs.mongodb.com/manual/reference/program/mongod/#cmdoption-mongod-logpath). Default is the stdout of the docker container, but you can also use something like `/var/log/mongodb/mongo.log`                    |
| ~~MONGO_LOG_PATH~~             | ~~/var/log/mongodb~~ | ~~Enable Loging to [LogPath](https://docs.mongodb.com/manual/reference/program/mongod/#cmdoption-mongod-logpath)~~ REPLACED BY `MONGO_LOG`                                                                                                         |
| MONGO_STORAGEENGINE            | wiredTiger           | Value for the [storageEngine](https://docs.mongodb.com/manual/reference/program/mongod/#cmdoption-mongod-storageengine) parameter                                                                                                                  |
| MONGO_WIREDTIGER_CACHE_SIZE_GB | NONE                 | Value for the [wiredTigerCacheSizeGB](https://docs.mongodb.com/manual/reference/program/mongod/#wiredtiger-options) parameter                                                                                                                      |
| MONGO_MAX_CONNECTIONS          | NONE                 | Value for the [maxConns](https://docs.mongodb.com/manual/reference/program/mongod/#cmdoption-mongod-maxconns) parameter if not equal `NONE`                                                                                                        |
| MONGO_REPLICA_SET_NAME         | NONE                 | If the param not equal `NONE` or "" set name for replSet [replication options](https://docs.mongodb.com/manual/reference/program/mongod/#replication-options)                                                                                      |
| MONGO_REPLICA_SKIP_INIT        | false                | If `true` (or `1`, `yes`, `on`), skip automatic `rs.initiate()` during startup even when `MONGO_REPLICA_SET_NAME` is set. Useful for adding secondary nodes to the cluster. |
| MONGO_BINDING                  | --bind_ip_all        | ip binding  [ip binding options](https://docs.mongodb.com/manual/reference/program/mongod/#cmdoption-mongod-bind-ip)                                                                                                                               |
| MONGO_EXTRA_ARGS               |                      | You can use every `mongod` [commandline option](https://docs.mongodb.com/manual/reference/program/mongod/#options)                                                                                                                                 |
| MONGO_REPLICA_KEY              | generate random      | Used for communication between replica sets [Replica Set to Keyfile Authentication](https://www.mongodb.com/docs/manual/tutorial/enforce-keyfile-access-control-in-existing-replica-set/). A generated key is kept in the data directory. Set the same key on all members of a replica set. |

An empty value means the same as `NONE`.

## Root user and password

If `MONGO_ROOT_PWD` is set, **the password from the environment always wins**. On every container start:

- `MONGO_ROOT_USERNAME` is created with the role `root` if it does not exist.
- Its password is set to `MONGO_ROOT_PWD`. A password that was changed inside the database (e.g. with `db.changeUserPassword()`) is only valid until the next start. To change it permanently, change the variable and recreate the container.
- The user itself is kept, including its id and additional roles.

All characters are allowed in user name and password. Changing `MONGO_ROOT_USERNAME` creates an additional user, the previous one is not removed.

In a replica set, use the same `MONGO_ROOT_USERNAME` and `MONGO_ROOT_PWD` on all members, and change the password on all of them.

## Replica Set

- Use a fixed `hostname` for the container. MongoDB stores the host name of every member, and without a fixed one it changes with each new container. Only a replica set with a single member and a generated host name is adjusted automatically.
- With a password and more than one member, set the same `MONGO_REPLICA_KEY` on all members.
- Start additional members with `MONGO_REPLICA_SKIP_INIT=true` and add them on the primary with `rs.add("<hostname>:<port>")`.
- The feature compatibility version is not changed automatically. Set it on the primary after all members are updated.

The container is ready when `MongoDb running with PID` shows up in the log.
