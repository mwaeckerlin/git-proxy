FROM python:alpine
RUN apk add --no-cache git
RUN adduser -D tester
# the mount point of the volume tokens, which takes the owner of this directory
RUN mkdir /tokens
RUN chown tester:tester /tokens
WORKDIR /tests
COPY requirements.txt ./
RUN pip install --no-cache-dir --root-user-action=ignore -r requirements.txt
RUN git config --system user.name runner
RUN git config --system user.email runner@example.org
RUN git config --system init.defaultBranch master
COPY *.py ./
USER tester
