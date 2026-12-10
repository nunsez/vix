module posts

import vix

// Route names the post routes, relative to the mount point. One path can carry
// two names: `index` is the list, `create` the form that adds to it.
pub enum Route {
	index   @[vix.Path: '/posts']
	create  @[vix.Path: '/posts']
}

// Post is the resource this module serves.
pub struct Post {
pub:
	id    int
	title string
}

// NewPost is the request body of `create`. Its fields are `pub` because the
// decoder fills them and a client of this module builds one.
pub struct NewPost {
pub:
	title string
}

// Posts is the controller. The list is mutable, so `create` takes a mutable
// receiver and the next request sees the post it added.
@[heap]
pub struct Posts {
mut:
	items []Post
	next  int
}

// new returns an empty controller.
pub fn new() &Posts {
	return &Posts{
		next: 1
	}
}

// index answers with every post as JSON.
pub fn (p &Posts) index(mut c vix.Ctx) ! {
	c.resp.json(p.items)
}

// create decodes the JSON body, rejects an empty title and answers with the post
// it stored. A body that is not JSON is the framework's `400 invalid_json`, so the
// handler reads only the fields it validates.
pub fn (mut p Posts) create(mut c vix.Ctx) ! {
	body := c.req.json[NewPost]()!
	title := body.title.trim_space()
	if title == '' {
		return vix.fail(status: 422, code: 'empty_title', message: 'a post needs a title')
	}
	post := Post{
		id:    p.next
		title: title
	}
	p.next++
	p.items << post
	c.resp.status(201)
	c.resp.json(post)
}
