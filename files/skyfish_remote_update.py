#!/usr/bin/python3
# lastupdate: 2021-09-18 10:26 obata@mir-ai.co.jp

import sys
import json
import subprocess
import os
import re
import urllib.request
import urllib.parse
import shutil
import time
import hashlib

from urllib.error import URLError, HTTPError
import datetime

AWS_IMDS_TOKEN_URL = 'http://169.254.169.254/latest/api/token'
AWS_INSTANCE_ID_GET_URL = 'http://169.254.169.254/latest/meta-data/instance-id/'
LARAVEL_PERMS_SCRIPT = '/home/ec2-user/bin/laravel_shared_perms.sh'
FINISHED_REQUEST_FILE = '/home/ec2-user/deploy/remote_deploy_finished_request_id.txt'
LOG_FILE = '/home/ec2-user/deploy/remote_deploy_log.txt'
API_HASH_SEED = 'm1ra1eAp1Dep10y'
# update_deploy で裏更新に失敗し、表反映を行わなかったときのメッセージ (456L 側はこの文字列で判定する)
UPDATE_FAILED_MESSAGE = 'Update failed, deploy skipped'
# 進捗の一報のメッセージ (456L 側で「裏更新開始」「ファイル設置済」「裏更新完了」と表示する)
PROGRESS_UPDATE_STARTED = 'Update started'
PROGRESS_FILES_PLACED = 'Files placed'
PROGRESS_UPDATE_OK = 'Update OK'

response = {}
instance_id = ''
has_error = False
error_messages = ''

def main(argvs):
    global instance_id
    global response

    response = init_response()
    response['instance_id'] = get_instance_id()

    command = get_command()
    response['request_id'] = command['request_id']
    response['app_code'] = command['app_code']
    response['command'] = command['command']
    response['options'] = command['options']

    # 今回のリクエストIDをとる
    request_id = command['request_id']
    app_code = command['app_code']
    cmd_type = command['command']

    # これまでに完了したリクエストIDをとる
    finished_request_id = get_finished_request_id()
    #print (f"finished_request_id : {finished_request_id}")

    # これまでに終わったリクエストIDより、今回のリクエストが小さいか同じだったら、無視して終了
    if (int(finished_request_id) >= int(request_id)):
        #get_git_revision(app_code)
        #abort(f"request {request_id} already done")
        #log_write(f"finished_request_id : {finished_request_id}")
        exit(0)

    if not has_app(app_code):
        #log_write(f"not having app : {app_code}")
        exit(0)

    if cmd_type == 'update':
        exec_update_test(app_code)

    elif cmd_type == 'env':
        exec_update_env(app_code)

    elif cmd_type == 'deploy':
        exec_deploy(app_code)

    elif cmd_type == 'rollback':
        exec_rollback(app_code)

    elif cmd_type == 'update_deploy':
        exec_update_test(app_code)
        if has_error:
            # テストの更新に失敗したので live は切り替えない
            response['message'] = UPDATE_FAILED_MESSAGE
        else:
            time.sleep(5)
            exec_deploy(app_code)
            response['message'] = 'Update + Deploy OK'

    get_git_revision(app_code)

    save_finished_request_id()

    response['success'] = 'Y'

    report_exit()

def exec_update_test(app_code):
    # 「裏更新開始」を一報
    report_progress(PROGRESS_UPDATE_STARTED)

    tgt_dir = f"/var/www/production/{app_code}/test"
    os.chdir(tgt_dir)

    cmd = "/usr/bin/git pull"
    run_cmd(cmd.split())

    update_env(app_code)

    cmd = "composer install  --optimize-autoloader --no-dev"
    run_cmd(cmd.split())

    # 「ファイル設置済」を一報 (git pull・.env 更新・composer install が成功したとき)
    if not has_error:
        report_progress(PROGRESS_FILES_PLACED)

    cmd = "/usr/bin/php artisan optimize:clear"
    run_cmd(cmd.split())

    cmd = "/usr/bin/php artisan config:cache"
    run_cmd(cmd.split())

    cmd = "/usr/bin/php artisan route:cache"
    run_cmd(cmd.split())

    cmd = "/usr/bin/php artisan view:cache"
    run_cmd(cmd.split())

    cmd = "/usr/bin/php artisan queue:restart"
    run_cmd(cmd.split())

    cmd = "/usr/bin/php artisan migrate --isolated --force"
    run_cmd(cmd.split())

    set_laravel_perms()

    cmd = "sudo killall -USR2 php-fpm"
    run_cmd(cmd.split())

    # 「裏更新完了」を一報 (update_deploy のとき。update は最終結果の 'Update OK' で分かるので送らない)
    if not has_error and response['command'] == 'update_deploy':
        report_progress(PROGRESS_UPDATE_OK)

    response['message'] = 'Update OK'

def exec_update_env(app_code):
    tgt_dir = f"/var/www/production/{app_code}/test"
    os.chdir(tgt_dir)

    update_env(app_code)

    cmd = "/usr/bin/php artisan optimize:clear"
    run_cmd(cmd.split())

    cmd = "/usr/bin/php artisan config:cache"
    run_cmd(cmd.split())

    cmd = "/usr/bin/php artisan route:cache"
    run_cmd(cmd.split())

    cmd = "/usr/bin/php artisan view:cache"
    run_cmd(cmd.split())

    #cmd = "sudo /usr/local/bin/supervisorctl reload"
    #run_cmd(cmd.split())

    cmd = "/usr/bin/php artisan queue:restart"
    run_cmd(cmd.split())

    cmd = "/usr/bin/php artisan migrate --isolated --force"
    run_cmd(cmd.split())

    set_laravel_perms()

    response['message'] = '.env update OK'

def exec_deploy(app_code):
    global response;

    tgt_dir = f"/var/www/production/{app_code}"
    os.chdir(tgt_dir)

    cmd = "ls --full-time sky/.git/FETCH_HEAD"
    result_sky = run_cmd(cmd.split())
    result_sky = get_date_from_ls_output(result_sky)

    cmd = "ls --full-time fish/.git/FETCH_HEAD"
    result_fish = run_cmd(cmd.split())
    result_fish = get_date_from_ls_output(result_fish)

    #print (f"FETCH_HEAD sky  = {result_sky}" )
    #print (f"FETCH_HEAD fish = {result_fish}" )

    if result_sky == result_fish:
        cmd = "ls --full-time sky/.env"
        result_sky = run_cmd(cmd.split())
        result_sky = get_date_from_ls_output(result_sky)

        cmd = "ls --full-time fish/.env"
        result_fish = run_cmd(cmd.split())
        result_fish = get_date_from_ls_output(result_fish)

        #print (f"env sky  = {result_sky}" )
        #print (f"env fish = {result_fish}" )


    if (result_sky > result_fish):
        cmd = "ln -nfs sky live"
        run_cmd(cmd.split())

        cmd = "ln -nfs fish test"
        run_cmd(cmd.split())

        #print (f"sky goes live")
    else:
        cmd = "ln -nfs fish live"
        run_cmd(cmd.split())

        cmd = "ln -nfs sky test"
        run_cmd(cmd.split())

        #print (f"fish goes live")

    tgt_dir = f"/var/www/production/{app_code}/live"
    os.chdir(tgt_dir)

    cmd = "/usr/bin/php artisan queue:restart"
    run_cmd(cmd.split())

    cmd = "sudo killall -USR2 php-fpm"
    run_cmd(cmd.split())

    response['message'] = 'Deploy OK'

def exec_rollback(app_code):
    global response;

    tgt_dir = f"/var/www/production/{app_code}"
    os.chdir(tgt_dir)

    cmd = "ls --full-time sky/.git/FETCH_HEAD"
    result_sky = run_cmd(cmd.split())
    result_sky = get_date_from_ls_output(result_sky)

    cmd = "ls --full-time fish/.git/FETCH_HEAD"
    result_fish = run_cmd(cmd.split())
    result_fish = get_date_from_ls_output(result_fish)

    #print (f"sky  = {result_sky}" )
    #print (f"fish = {result_fish}" )

    if (result_sky < result_fish):
        cmd = "ln -nfs sky live"
        run_cmd(cmd.split())

        cmd = "ln -nfs fish test"
        run_cmd(cmd.split())

        #print (f"sky goes live")
    else:
        cmd = "ln -nfs fish live"
        run_cmd(cmd.split())

        cmd = "ln -nfs sky test"
        run_cmd(cmd.split())

        #print (f"fish goes live")

    cmd = "sudo killall -USR2 php-fpm"
    run_cmd(cmd.split())

    response['message'] = 'Rollback OK'

def get_date_from_ls_output(ls_output):
    # -rw-r--r-- 1 ec2-user ec2-user 2458 2021-06-30 09:10:04.696822255 +0900 sky/.git/FETCH_HEAD
    l_splited = ls_output.split()

    # 2021-06-30 09:10:04.696822255 +0900 sky/.git/FETCH_HEAD
    return ' '.join(l_splited[5:])

def get_git_revision(app_code):

    get_git_rev(app_code, 'test')
    get_git_rev(app_code, 'live')

def get_git_rev(app_code, stage):
    global response

    tgt_dir = f"/var/www/production/{app_code}/{stage}"
    os.chdir(tgt_dir)

    cmd = "/usr/bin/git rev-parse HEAD"
    git_rev = run_cmd(cmd.split())
    response[stage + "_git_revision"] = git_rev

    #print (f"get_git_rev {app_code}, {stage}, {git_rev}")

    cmd = f"/usr/bin/git log -n 1 {git_rev}"
    response[stage + "_last_pull_time"] = ''
    response[stage + "_last_commit_time"] = ''
    response[stage + "_last_commit_msg"] = ''

    git_detail = run_cmd(cmd.split())

    for git_detail in git_detail.split("\n"):
        if 'Date: ' in git_detail:
            response[stage + "_last_commit_time"] = git_detail.replace('Date: ', '')
        response[stage + "_last_commit_msg"] = git_detail.strip()

    #print (f"git_detail")
    #print (response[stage + "_last_commit_at"])
    #print (response[stage + "_last_commit_msg"])

def set_laravel_perms():
    # storage / bootstrap/cache を apache と ec2-user の両方で読み書きできるようにする
    # (カレントディレクトリの Laravel が対象)
    if os.access(LARAVEL_PERMS_SCRIPT, os.X_OK):
        run_cmd([LARAVEL_PERMS_SCRIPT, '.'])
    else:
        cmd = "touch storage/logs/laravel.log"
        run_cmd(cmd.split())

        cmd = "sudo /bin/chmod -R a+w storage"
        run_cmd(cmd.split())

        cmd = "sudo /bin/chmod -R a+w bootstrap/cache"
        run_cmd(cmd.split())

def run_cmd(cmd):
    global has_error, error_messages

    #print ('% ' + ' '.join(cmd))
    cmd_str = ' '.join(cmd)
    try:
        res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        ret_code = res.returncode
        stdout = res.stdout.decode('utf-8').strip()
        stderr = res.stderr.decode('utf-8').strip()
        stdout = re.sub(r"[ ]+", " ", stdout)
        stderr = re.sub(r"[ ]+", " ", stderr)
        msg = f"({ret_code}) {cmd_str}: {stdout} {stderr}"
        msg = msg.replace("\n", '')
        # Raise error flag
        if (ret_code != 0):
            has_error = True
            error_messages += msg

    except Exception as e:
        msg = f"Exception {cmd_str} : " + str(e)
        has_error = True
        error_messages += msg
        stdout = msg

    log_write(msg)

    return stdout
    #sys.stdout.buffer.write(res.stdout)

def abort(msg):
    response['message'] = msg

    log_write(msg)
    put_result()
    exit(1)

def report_progress(message):
    # 処理の途中経過を 456L に一報する (456L はデプロイ画面に表示するだけで、最終結果としては扱わない)
    # 一報に失敗しても更新処理は止めない
    progress = dict(response)
    progress['message'] = message
    progress['progress'] = 'Y'

    url = f"https://deploy.pub-sec.net/api/put_result/{progress['instance_id']}/{progress['request_id']}"
    try:
        http_call_post(url, {}, sign_result(progress))
    except Exception as e:
        log_write(f"report_progress failed ({message}): {e}")

def report_exit():
    if has_error:
        if response['message'] == UPDATE_FAILED_MESSAGE:
            # 表反映を行わなかったことが 456L 側で分かるよう、メッセージを残す
            response['message'] = f"ERR {UPDATE_FAILED_MESSAGE}: {error_messages}"
        else:
            response['message'] = f"ERR {error_messages}"

    log_write(response['message'], True)
    put_result()
    exit(0)

def log_write(msg, detail = False):
    my_mkdir(LOG_FILE)

    with open(LOG_FILE, mode='a') as f:
        dt_now = datetime.datetime.now()
        dt_str = dt_now.strftime('%Y/%m/%d %H:%M:%S')
        response_str = json.dumps(response)
        if (detail):
            f.write(f"[{dt_str}] {msg} : {response_str}\n")
        else:
            f.write(f"[{dt_str}] {msg}\n")

def has_app(app_code):
    dir = f"/var/www/production/{app_code}"

    return os.path.isdir(dir)

def get_finished_request_id():
    if (os.path.isfile(FINISHED_REQUEST_FILE)):
        with open(FINISHED_REQUEST_FILE) as f:
            v = f.read()
            if str.isdecimal(v):
                return int(v)
    return 0

def my_mkdir(filename):
    dirname = os.path.dirname(filename)
    if not os.path.isdir(dirname):
        os.makedirs(dirname)

def save_finished_request_id():

    my_mkdir(FINISHED_REQUEST_FILE)
    # 今回終わったリクエストIDを保存する
    with open(FINISHED_REQUEST_FILE, mode='w') as f:
        f.write(str(int(response['request_id'])))

def get_command():
    instance_id = response['instance_id']
    api_url = f"https://deploy.pub-sec.net/api/get_request/{instance_id}"
    #print (f"api_url = {api_url}")

    headers = {
        "Content-Type" : "application/json"
    }

    result = http_call(api_url, headers)

    if not result:
        #log_write(f"api return empty.")
        exit(0)

    if '{' not in result:
        abort("corrupted reply JSON")

    cmd = json.loads(result)

    if ('request_id' not in cmd):
        abort("no request_id in reply JSON")

    if ('app_code' not in cmd):
        abort("no app_code in reply JSON")

    if ('command' not in cmd):
        abort("no command in reply JSON")

    return cmd

def put_result():
    global response

    instance_id = response['instance_id']
    request_id = response['request_id']

    api_url = f"https://deploy.pub-sec.net/api/put_result/{instance_id}/{request_id}"
    #print (f"api_url = {api_url}")

    headers = {
        "Content-Type" : "application/json"
    }
    result = http_call_post(api_url, headers, sign_result(response))
    return result

def sign_result(payload):
    # 456L が結果報告を確かめられるよう、送信時刻 (rt) とハッシュ (rh) を付ける
    # rh = sha256("{rt}{API_HASH_SEED}{instance_id}{request_id}{app_code}")
    signed = dict(payload)
    request_time = int(time.time())
    original = f"{request_time}{API_HASH_SEED}{signed['instance_id']}{signed['request_id']}{signed['app_code']}".encode('utf8')
    signed['rt'] = request_time
    signed['rh'] = hashlib.sha256(original).hexdigest()
    return signed

def get_imds_token():
    # AL2023 は IMDSv2 必須（トークンなしの GET は 401 になる）なので、先にトークンを取得する
    request = urllib.request.Request(AWS_IMDS_TOKEN_URL, method='PUT', headers={'X-aws-ec2-metadata-token-ttl-seconds': '60'})
    try:
        with urllib.request.urlopen(request, timeout=3) as response:
            return response.read().decode("utf-8")
    except Exception as e:
        print(e, 'get_imds_token : error occurred')
        return ''

def get_instance_id():
    token = get_imds_token()
    # トークンが取れなければ IMDSv1（ヘッダーなし）で試す
    headers = {'X-aws-ec2-metadata-token': token} if token else {}
    instance_id = http_call(AWS_INSTANCE_ID_GET_URL, headers)
    #print (f"instance_id = {instance_id}")
    if not instance_id:
        abort(f"could not get instance_id")
    return instance_id

def http_call(url, headers = {}):

    request = urllib.request.Request(url, method='GET', headers=headers)

    try:
        with urllib.request.urlopen(request) as response:

            response_body = response.read().decode("utf-8")
            return response_body

    except Exception as e:
        #import traceback
        #traceback.print_exc()
        print(e, 'http_call : error occurred', url)

        # 一旦サーバにおくって、サーバからパーミッションエラーを返してもらう
        return ''

def http_call_post(url, headers = {}, payload = {}):
    #print (url)
    #print (headers)
    #print (payload)

    headers = {
        "Content-Type" : "application/json"
    }
    method = 'POST'
    params = payload
    json_data = json.dumps(params).encode("utf-8")

    # ログファイルに吐き出し
    #print ("◇SERVER_REQUEST : " + json.dumps(params))

    request = urllib.request.Request(url, method=method, headers=headers, data=json_data)

    try:
        # サーバコール
        with urllib.request.urlopen(request, timeout=8) as response:

            # サーバとの通信に成功した
            response_body = response.read().decode("utf-8")
            log_write("◇SERVER_RESPONSE : " + response_body)
            return response_body

    except HTTPError as e:
        error_desc = e.read().decode("utf-8").replace("\n", "")
        log_write (f"◇ERROR_RESPONSE : {url}: " + error_desc)

        # エラーの応答は JSON とは限らない (認証エラーの 513 など) ので、読めなくても止まらないようにする
        try:
            error_response = json.loads(error_desc)
        except ValueError:
            error_response = {'status_code': str(e.code), 'message': error_desc[:200]}
        status_code = get_key(error_response, 'status_code')
        message = get_key(error_response, 'message')
        log_write (f"SERVER ERROR: {url}: {status_code} : {message}")

        return message

    exit(0)

# キーがなくてもエラーで止まらないように関数を挟んでいます
def get_key(dic, key):
    if (key in dic):
        return str(dic[key])
    else:
        return str('')

def init_response():

    response = {
        'request_id'           : 0,
        'app_code'             : '',
        'instance_id'          : '',
        'command'              : '',
        'options'              : '',
        'message'              : '',
        'success'              : 'N',
        'test_git_revision'    : '',
        'test_last_pull_time'  : '',
        'test_last_commit_time': '',
        'test_last_commit_msg' : '',
        'live_git_revision'    : '',
        'live_last_pull_time'  : '',
        'live_last_commit_time': '',
        'live_last_commit_msg' : ''
    }

    return response

def update_env(app_code):
    global has_error, error_messages

    # Make hash for authorization
    request_time = int(time.time())
    original = f"{request_time}{API_HASH_SEED}{app_code}".encode('utf8')
    #print (f"update_env() original {original}")
    request_hash = hashlib.sha256(original).hexdigest()

    # call deploy api to get latest production env.
    api_url = f"https://deploy.pub-sec.net/api/get_env/{app_code}?rh={request_hash}&rt={request_time}"

    headers = {
        "Content-Type" : "application/json"
    }

    result = http_call(api_url, headers)

    if not result:
        has_error = True
        error_messages += f"[update_env] no result"
        #log_write(f"api return empty.")
        return

    if '{' not in result:
        has_error = True
        error_messages += f"[update_env] invalid json"
        return

    cmd = json.loads(result)

    if ('success' not in cmd):
        has_error = True
        error_messages += f"[update_env] no success"
        return

    if ('production_env' not in cmd):
        has_error = True
        error_messages += f"[update_env] no production_env"
        return

    production_env = cmd['production_env']

    # Check if env file contains proper entry

    if ('APP_NAME' not in production_env):
        has_error = True
        error_messages += f"[update_env] no APP_NAME"
        return

    # backup current env file
    tgt_path = f"/var/www/production/{app_code}/test/.env"

    if os.path.exists(tgt_path):
        # Make backup
        dt_now = datetime.datetime.now()
        dt_str = dt_now.strftime('-%Y%m%d-%H%M%S')
        backup_path = tgt_path + dt_str
        shutil.copyfile(tgt_path, backup_path)

    # Overwrite env file in test .env
    with open(tgt_path, mode='w') as f:
        f.write(production_env)
        #print (f"overwrite {tgt_path}")

if __name__ == "__main__":
    main(sys.argv[1:])
