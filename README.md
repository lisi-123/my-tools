# 我的工具

<br>

## 1.nginx一键安装

执行安装脚本：


```bash
wget -O auto_ssl.sh https://raw.githubusercontent.com/lisi-123/my-tools/main/auto_ssl.sh
chmod +x auto_ssl.sh
./auto_ssl.sh

```


配置文件路径：/etc/nginx/sites-available

index.html 文件路径：/var/www/html

修改配置后重启 nginx 

```bash
systemctl reload nginx

```

<br>

## 2.一键签发ip证书


```bash
wget -O auto_ssl.sh https://raw.githubusercontent.com/lisi-123/my-tools/main/ip-ssl.sh
chmod +x ip-ssl.sh
./ip-ssl.sh

```


