.PHONY: lint
lint:
	ansible-lint
	ansible-playbook --syntax-check -i inventory/example.yml site.yml
	ansible-playbook --syntax-check -i inventory/example.yml recover.yml
	ansible-playbook --syntax-check -i inventory/example.yml vm.yml
