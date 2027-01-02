FROM legionio/legion:latest
RUN apk update && apk add build-base tzdata postgresql-dev mysql-client mariadb-dev gcc git

COPY lib/legion/extensions/conditioner/version.rb /tmp/conditioner-version.rb
RUN conditioner_version="$(ruby -r /tmp/conditioner-version -e 'print Legion::Extensions::Conditioner::VERSION')" && \
    gem install lex-conditioner --version "$conditioner_version" --no-document --no-prerelease
CMD ruby --yjit $(which legionio)
