#!/bin/bash

# Проверка что запускается от root
if [ $(id -u) -ne 0 ] &>/dev/null; then
  echo "Запустите от root"
  exit 1
fi

# Путь до файла конфигурации
source /usr/local/etc/backup.conf
 
# Вызов функции cleanup после выполнения прерывания
trap cleanup INT TERM
trap cleanup_exit EXIT
 
# Одновременный вывод в консоль и в лог файл
# exec > >(tee -a "$LOG_FILE") 2>&1
 
cleanup() {
  log_info "Завершение скрипта после прерывания..."
  # Добавить что то если нужно
  exit 1
}
 
cleanup_exit() {
  log_info "Завершение скрипта..."
  # Добавить что то если нужно
  exit 1
}
 
# Функции логирования
log_info() {
  echo "$(date +'%Y-%m-%d %H:%M:%S') INFO: $1" | tee -a "$LOG_FILE"
}
 
log_warn() {
  echo "$(date +'%Y-%m-%d %H:%M:%S') WARN: $1" | tee -a "$LOG_FILE"
}
 
log_error() {
  echo "$(date +'%Y-%m-%d %H:%M:%S') ERROR: $1" | tee -a "$LOG_FILE"
}
 
# Создаем backup каталог
mkdir -p "$BACKUP_DIR"
 
# Проверка, установлен ли lbzip2 и rsync
if ! command -v lbzip2 &> /dev/null; then
  log_error "Ошибка: lbzip2 не установлен. Установите lbzip2 и повторите попытку."
  exit 1
fi
 
if ! command -v rsync &> /dev/null; then
  log_error "Ошибка: rsync не установлен. Установите rsync и повторите попытку."
  exit 1
fi
 
# Функция для получения пути до директории supervisor
get_supervisor_dir() {
  local server=$1
  local supervisor_dir=""
 
  # Проверяем наличие каталогов в порядке приоритета
  if ssh -i "$SSH_KEY_PATH" -p "$SSH_PORT" root@"$server" "test -d /etc/supervisord.d" 2>/dev/null; then
    supervisor_dir="/etc/supervisord.d"
  elif ssh -i "$SSH_KEY_PATH" -p "$SSH_PORT" root@"$server" "test -d /etc/supervisor" 2>/dev/null; then
    supervisor_dir="/etc/supervisor"
  else
    log_error "Не найден каталог supervisor на сервере $server"
    return 1
  fi
 
  #log_info "На сервере $server путь до supervisor $supervisor_dir"
  echo $supervisor_dir
  return 0
}
 
get_databases(){
  scp -i "$SSH_KEY_PATH" -P "$SSH_PORT" root@"$KS_IP":/opt/r7-office/Api/appsettings.json .
  # Проверка кода выхода
  SCP_EXIT_STATUS=$?
 
  # Обработка результата
  if [ $SCP_EXIT_STATUS -eq 0 ]; then
      log_info "Файл конфигурации удалось скопировать"
  else
      log_error "Файл конфигурации не удалось скопировать"
      exit 1 # Завершаем скрипт с ошибкой
  fi
 
  # Данные для авторизации в PostgreSQL
  DB_PATH_PARAM=./appsettings.json
  PSQL_HOST=$(grep -oP "Host=[^\";]*" $DB_PATH_PARAM | head -1 | cut -d'=' -f2);
  PSQL_DB_NAME=$(grep -oP "Database=[^\";]*" $DB_PATH_PARAM | head -1 | cut -d'=' -f2);
  PSQL_USER=$(grep -oP "Username=[^\";]*" $DB_PATH_PARAM | head -1 | cut -d'=' -f2);
  PSQL_PASS=$(grep -oP "Password=[^\";]*" $DB_PATH_PARAM | head -1 | cut -d'=' -f2);
  PSQL_PORT=$(grep -oP "Port=[^\";]*" $DB_PATH_PARAM | head -1 | cut -d'=' -f2);
 
  export PGPASSWORD=$PSQL_PASS
  PSQL="psql -b -h$PSQL_HOST -p$PSQL_PORT -d$PSQL_DB_NAME -U$PSQL_USER"
  echo "DB_HOST=$PSQL_HOST"
  echo "DB_PORT=$PSQL_PORT"
  echo "DB_NAME=$PSQL_DB_NAME"
  echo "DB_USER=$PSQL_USER"
  echo "PSQL=$PSQL"
 
 
  # Удалить файл конфигурации
  rm -rf $DB_PATH_PARAM
 
  # Очистка от старых дампов
  rm -rf $BACKUP_DIR/cddisk_db_*.tar.gz
 
  local db_backup_file="$BACKUP_DIR/cddisk_db_$BACKUP_DATE.tar.gz"
  pg_dump -v -h $PSQL_HOST -U $PSQL_USER -d $PSQL_DB_NAME -F c -c -f "$db_backup_file"
 
  if [ $? -eq 0 ]; then
    log_info "Бэкап успешно создан"
  else
    log_error "Бэкап создан с ошибкой"
    exit 1 # Завершаем скрипт с ошибкой
  fi
 
}
 
# Время начала создания бэкапа
START_BACKUP_TIME=$(date +'%Y-%m-%d %H:%M:%S')
log_info "Начало резервного копирования: $START_BACKUP_TIME"
 
# Получить каталоги supervisor
KS_SUPERVISOR_DIR=$(get_supervisor_dir $KS_IP)
SRCH_SUPERVISOR_DIR=$(get_supervisor_dir $SRCH_IP)
 
mkdir -p $BACKUP_DIR/ds/etc/r7-office
mkdir -p $BACKUP_DIR/ds/var/www/r7-office
mkdir -p $BACKUP_DIR/ks/$KS_SUPERVISOR_DIR
mkdir -p $BACKUP_DIR/ks/opt/r7-office
mkdir -p $BACKUP_DIR/ks/var/r7-office
mkdir -p $BACKUP_DIR/ks/var/www/r7-office
mkdir -p $BACKUP_DIR/srch/opt/r7-office
mkdir -p $BACKUP_DIR/srch/$SRCH_SUPERVISOR_DIR
mkdir -p $BACKUP_DIR/srch/var/r7-office
mkdir -p $BACKUP_DIR/nfs/mnt/
 
rsync_msg(){
  code_err=$1
  host_ip=$2
  # Проверяем код возврата
  if [ $code_err -eq 23 ]; then
    log_error "Ошибка: rsync не установлен или произошла другая фатальная ошибка на удаленном хосте $host_ip. (code 23).  Проверьте установку rsync или настройки сети."
    exit 1
  elif [ $code_err -ne 0 ]; then
    log_error "Ошибка rsync (code $code_err) при копировании с $host_ip. Смотрите лог: $LOG_FILE"
    exit 1
  fi
 
  log_info "Копирование с $host_ip завершено успешно."
}
 
# Получить дамп базы
get_databases
 
# RSYNC копирование данных с удаленныx серверов
log_info "Начало копирования с сервера $DS_IP из каталога /etc/r7-office"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" root@$DS_IP:/etc/r7-office $BACKUP_DIR/ds/etc/
rsync_msg $? $DS_IP
log_info "Начало копирования с сервера $DS_IP из каталога /var/www/r7-office"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" root@$DS_IP:/var/www/r7-office $BACKUP_DIR/ds/var/www/
rsync_msg $? $DS_IP
log_info "Начало копирования с сервера $KS_IP из каталога $KS_SUPERVISOR_DIR"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" root@$KS_IP:$KS_SUPERVISOR_DIR $BACKUP_DIR/ks/$KS_SUPERVISOR_DIR/
rsync_msg $? $KS_IP
log_info "Начало копирования с сервера $KS_IP из каталога /opt/r7-office"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" root@$KS_IP:/opt/r7-office $BACKUP_DIR/ks/opt/
rsync_msg $? $KS_IP
log_info "Начало копирования с сервера $KS_IP из каталога /var/r7-office"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" root@$KS_IP:/var/r7-office $BACKUP_DIR/ks/var/
rsync_msg $? $KS_IP
log_info "Начало копирования с сервера $KS_IP из каталога /var/www/r7-office"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" root@$KS_IP:/var/www/r7-office $BACKUP_DIR/ks/var/www/
rsync_msg $? $KS_IP
log_info "Начало копирования с сервера $SRCH_IP из каталога /opt/r7-office"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" root@$SRCH_IP:/opt/r7-office $BACKUP_DIR/srch/opt/
rsync_msg $? $SRCH_IP
log_info "Начало копирования с сервера $SRCH_IP из каталога $SRCH_SUPERVISOR_DIR"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" root@$SRCH_IP:$SRCH_SUPERVISOR_DIR $BACKUP_DIR/srch/$SRCH_SUPERVISOR_DIR/
rsync_msg $? $SRCH_IP
log_info "Начало копирования с сервера $SRCH_IP из каталога /var/r7-office"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" root@$SRCH_IP:/var/r7-office $BACKUP_DIR/srch/var/
rsync_msg $? $SRCH_IP
log_info "Начало копирования с сервера $NFS_IP из каталога /mnt/nfs"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" root@$NFS_IP:/mnt/ $BACKUP_DIR/nfs/mnt/
rsync_msg $? $NFS_IP
 
# Создание архива с бэкапом
BACKUP_DATE=$(date +'%Y-%m-%d %H:%M:%S')
 
log_info "Формируется архив..."
tar cvf "$BACKUP_DIR/cddisk-${BACKUP_DATE}.tar.bz2" --selinux --use-compress-prog="lbzip2 -k -n$NUM_CORES" $BACKUP_DIR/ds/etc/r7-office $BACKUP_DIR/ds/var/www/r7-office $BACKUP_DIR/ks/$KS_SUPERVISOR_DIR $BACKUP_DIR/ks/opt/r7-office $BACKUP_DIR/ks/var/r7-office $BACKUP_DIR/ks/var/www/r7-office $BACKUP_DIR/srch/opt/r7-office $BACKUP_DIR/srch/$SRCH_SUPERVISOR_DIR $BACKUP_DIR/srch/var/r7-office $BACKUP_DIR/nfs/mnt $db_backup_file
if [ $? -eq 0 ]; then
    log_info "Архив успешно создан"
 
  else
    log_error "Архив создан с ошибкой"
    exit 1 # Завершаем скрипт с ошибкой
  fi
# Время завершения бекапирования
END_BACKUP_TIME=$(date +'%Y-%m-%d %H:%M:%S')
log_info "Завершение резервного копирования: $end_time"
  
# Время в секундах работы бекапирования
START_TIMESTAMP=$(date -d "$START_BACKUP_TIME" +%s)
END_TIMESTAMP=$(date -d "$END_BACKUP_TIME" +%s)
TOTAL_DURATION=$((END_TIMESTAMP - START_TIMESTAMP))
log_info "Общее время выполнения: $TOTAL_DURATION секунд"
  
log_info "Завершение резервного копирования: $(date +'%Y-%m-%d %H:%M:%S')"
